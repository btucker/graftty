#if os(macOS)
import AppKit
import SwiftUI
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

@MainActor
struct WorkspaceInputRequestLayoutTests {
    @Test("@spec TERM-12.68: When an agent input request appears, changes, or clears on Mac or mobile, the application shall update a single-line banner below the pane controls without covering recovery controls or resizing a Mac or embedded mobile terminal. While the banner is visible, the application shall offer a way to read the full question and a visible control that hides the banner for that request while keeping the question pending and the terminal size fixed.", arguments: [CGSize(width: 380, height: 400), CGSize(width: 220, height: 128)])
    func inputRequestDoesNotResizeTerminal(size: CGSize) async throws {
        _ = NSApplication.shared
        let state = RequestState()
        let terminal = NSView()
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10000, y: -10000), size: size),
            styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: Fixture(state: state, terminal: terminal).frame(width: size.width, height: size.height)
            .environment(\.colorScheme, .dark).environment(\.accessibilityEnabled, true))
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await Task.sleep(for: .milliseconds(50))
        let original = terminal.frame
        try #require(original.height == size.height - 32)
        for question in ["Pick an approach?", String(repeating: "A longer question that wraps onto another line. ", count: 5), nil] {
            state.question = question
            try #require(state.context.question == question)
            try await Task.sleep(for: .milliseconds(50))
            window.contentView?.layoutSubtreeIfNeeded()
            #expect(terminal.frame == original, "Changing the question must not resize the terminal")
            #expect(state.bannerHeight <= 44)
            #expect(state.bannerHeight < terminal.bounds.height)
            if question == "Pick an approach?", size.width == 380, let directory = ProcessInfo.processInfo.environment["GRAFTTY_TEST_SCREENSHOT_DIR"] {
                let url = URL(fileURLWithPath: directory)
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try #require(bitmap.representation(using: .png, properties: [:]))
                    .write(to: url.appendingPathComponent("question-overlay.png"))
            }
        }
        func clickBanner(x: CGFloat) throws {
            let y = state.bannerHeight / 2
            let point = terminal.convert(NSPoint(x: x,
                y: terminal.isFlipped ? y : terminal.bounds.height - y), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            }
        }
        if size.width == 380 {
            state.question = "Pick an approach?"
            try await Task.sleep(for: .milliseconds(50))
            try clickBanner(x: terminal.bounds.width - 74)
            try await Task.sleep(for: .milliseconds(50))
            #expect(state.selection == "asking", "The visible Go to question button must receive a native click")
            let fullQuestion = "Full question \(UUID()): " + String(repeating: "Read this entire request before choosing. ", count: 8)
            state.question = fullQuestion
            try await Task.sleep(for: .milliseconds(50))
            try clickBanner(x: 100)
            func questionIsOpen() -> Bool {
                NSApp.windows.contains { $0 !== window && $0.isVisible && accessibilityContains(fullQuestion, in: $0) }
            }
            for _ in 0..<50 where !questionIsOpen() { try await Task.sleep(for: .milliseconds(20)) }
            #expect(questionIsOpen(),
                "Selecting a truncated banner must open the complete question")
            #expect(terminal.frame == original)
            state.question = nil
            for _ in 0..<50 where questionIsOpen() { try await Task.sleep(for: .milliseconds(20)) }
            #expect(!questionIsOpen(), "Clearing a request must dismiss its question popover")
        }

        state.question = "Pick an approach?"
        try await Task.sleep(for: .milliseconds(50))
        try #require(state.bannerHeight > 0)
        try clickBanner(x: terminal.bounds.width - 24)
        try await Task.sleep(for: .milliseconds(50))
        #expect(state.bannerHeight == 0)
        #expect(state.context.question == state.question)
        #expect(terminal.frame == original)

        state.stageID = UUID()
        try await Task.sleep(for: .milliseconds(50))
        #expect(state.bannerHeight == 0, "Moving the overlay to another stage pane must preserve a dismissal")

        let originalRequestTime = try #require(state.requestTime)
        state.requestTime = originalRequestTime.addingTimeInterval(1)
        try await Task.sleep(for: .milliseconds(50))
        try #require(state.bannerHeight > 0, "A new request with the same question must show a new banner")

        try clickBanner(x: terminal.bounds.width - 24)
        state.requestTime = originalRequestTime
        try await Task.sleep(for: .milliseconds(50))
        #expect(state.bannerHeight == 0, "An older snapshot must not bring back a dismissed banner")

        state.requestTime = nil
        try await Task.sleep(for: .milliseconds(50))
        try #require(state.bannerHeight > 0)
        try clickBanner(x: terminal.bounds.width - 24)
        try await Task.sleep(for: .milliseconds(50))
        #expect(state.bannerHeight == 0)

        state.question = nil
        try await Task.sleep(for: .milliseconds(50))
        state.question = "Pick an approach?"
        try await Task.sleep(for: .milliseconds(50))
        #expect(state.bannerHeight > 0, "An undated question must reappear after its host clears and repeats it")
    }

    @Test func filesAndWordsLeaveTheBannerOneLine() async throws {
        _ = NSApplication.shared
        func height(evidence: Bool) async throws -> CGFloat {
            var recap = AttentionRecap(title: "T", completed: "C", next: "N", need: "Pick an approach?")
            if evidence { recap.files = ["Sources/App/Parser.swift", "Sources/App/Lexer.swift", "README.md"] }
            let stop = SidebarAgentStop(agentName: "Claude", stoppedAt: Date(timeIntervalSinceReferenceDate: 100), recap: recap,
                                        paneSlotID: "slot", providerSessionKey: "agent")
            var agent = AgentSessionInfo(id: "a", name: "a", provider: "claude", status: "running", sessionName: "asking")
            if evidence {
                agent.launchSource = AgentLaunchSource(launcherName: "lead", launcherWorktreePath: "/wt", launcherWorktreeName: "wt",
                    launchedAt: Date(), inputID: UUID(), inputAt: Date(),
                    words: String(repeating: "Split the parser out first, then the lexer. ", count: 8))
            }
            let context = SidebarWorktreeContext(worktree: .init(path: "/task", displayName: "Task", repoDisplayName: "Project",
                displayBranch: "task", state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
                layout: .leaf(sessionName: "asking", title: "Claude", attentionText: nil, isBusy: false, attentionSource: nil),
                sidebar: .init(id: "/task", projectID: "p", paneIDs: ["asking": "slot"], unseenAgentStop: stop, lastAgentStop: stop),
                agents: [agent]))
            try #require(context.question == "Pick an approach?")
            #expect(evidence == !context.questionFiles.isEmpty)
            let state = HeightState()
            let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 380, height: 400),
                styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = NSHostingView(rootView: Color.clear.frame(width: 380, height: 400)
                .overlay(alignment: .top) { WorkspaceInputRequest(context: context, selectedSession: "asking", onSelect: { _ in }) }
                .onPreferenceChange(WorkspaceInputRequestHeightKey.self) { state.height = $0 })
            window.orderFront(nil)
            defer { window.orderOut(nil); window.contentView = nil }
            try await Task.sleep(for: .milliseconds(50))
            return state.height
        }
        let plain = try await height(evidence: false)
        let withEvidence = try await height(evidence: true)
        #expect(plain > 0)
        #expect(withEvidence == plain, "Files and words belong in the full question view, not the banner")
        #expect(withEvidence <= 44)
    }

    @MainActor private final class HeightState { var height: CGFloat = 0 }

    private func accessibilityContains(_ label: String, in element: NSObject) -> Bool {
        for name in ["accessibilityLabel", "accessibilityValue"] {
            let selector = NSSelectorFromString(name)
            if element.responds(to: selector), element.perform(selector)?.takeUnretainedValue() as? String == label { return true }
        }
        let childrenSelector = NSSelectorFromString("accessibilityChildren")
        guard element.responds(to: childrenSelector),
              let children = element.perform(childrenSelector)?.takeUnretainedValue() as? [NSObject] else { return false }
        return children.contains { accessibilityContains(label, in: $0) }
    }

    @MainActor private final class RequestState: ObservableObject {
        @Published var question: String?
        @Published var selection: String?
        @Published var bannerHeight: CGFloat = 0
        @Published var stageID = UUID()
        @Published var requestTime: Date? = Date(timeIntervalSinceReferenceDate: 100)
        let dismissals = WorkspaceInputRequestDismissals()
        var context: SidebarWorktreeContext {
            return SidebarWorktreeContext(worktree: .init(path: "/task", displayName: "Task", repoDisplayName: "Project",
                displayBranch: "task", state: .running, isMainCheckout: false, prBadge: nil, stats: nil,
                attentionText: nil, layout: .leaf(sessionName: "asking", title: "Claude", attentionText: question,
                    isBusy: false, attentionSource: .agentStop, attentionTimestamp: requestTime)))
        }
    }

    private struct Fixture: View {
        @ObservedObject var state: RequestState
        let terminal: NSView
        var body: some View {
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    Text("Claude").frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12).frame(height: 32).background(Color.white.opacity(0.08))
                }
                TerminalProbe(view: terminal)
                    .overlay(alignment: .bottomLeading) {
                        Text("QUESTION-PROBE\n\nWhich implementation should I use?\n\n❯ 1. First option\n  2. Second option\n  3. Third option\n\nEnter to select")
                            .font(.system(.body, design: .monospaced)).padding(16)
                    }
                    .overlay(alignment: .top) {
                        WorkspaceInputRequest(context: state.context, selectedSession: "selected", onSelect: { state.selection = $0 })
                            .id(state.stageID)
                    }
                    .onPreferenceChange(WorkspaceInputRequestHeightKey.self) { state.bannerHeight = $0 }
                    .environment(state.dismissals)
                    .clipped()
            }
            .foregroundStyle(.white).background(Color(red: 0.09, green: 0.1, blue: 0.12))
        }
    }

    private struct TerminalProbe: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ nsView: NSView, context: Context) {}
    }
}
#endif
