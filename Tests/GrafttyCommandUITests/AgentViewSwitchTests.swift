#if os(macOS)
import AppKit
import SwiftUI
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

@MainActor
struct AgentViewSwitchTests {
    private func window(_ view: some View, width: CGFloat = 200, height: CGFloat = 80) async throws -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: height),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
        window.orderFront(nil)
        try await settle(window)
        return window
    }

    private func settle(_ window: NSWindow) async throws {
        for _ in 0..<5 {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    private func click(_ point: CGPoint, in window: NSWindow) throws {
        let location = window.convertPoint(fromScreen: point)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
        }
    }

    private func text(_ selector: String, of identifier: String, in window: NSWindow) throws -> String? {
        let host = try #require(window.contentView)
        let element = try #require(accessibilityElement(identifier, in: host))
        return element.perform(NSSelectorFromString(selector))?.takeUnretainedValue() as? String
    }

    @Test("@spec LAYOUT-1.20: The application shall draw the Agent view switch as one target holding a speech bubble and a terminal with a lit knob on the current mode, name it Agent view with the value Chat or Terminal, and call for one change of mode for each press anywhere in it.",
          arguments: [AgentViewMode.chat, .terminal], [CGSize(width: 60, height: 28), CGSize(width: 72, height: 44)])
    func aPressAnywhereFlipsOnce(mode: AgentViewMode, size: CGSize) async throws {
        var flips = 0
        let window = try await window(AgentViewSwitch(mode: mode, size: size, foreground: .white) { flips += 1 })
        defer { window.contentView = nil; window.close() }
        let host = try #require(window.contentView)
        #expect(try text("accessibilityLabel", of: "workspace.agentView.switch", in: window) == "Agent view")
        #expect(try text("accessibilityValue", of: "workspace.agentView.switch", in: window) == (mode == .chat ? "Chat" : "Terminal"))
        let frame = try #require(accessibilityFrame("workspace.agentView.switch", in: host))
        #expect(abs(frame.width - size.width) < 1 && abs(frame.height - size.height) < 1)

        // The knob's half, the other half, and the gap between the icons.
        for (index, x) in [0.1, 0.5, 0.9].enumerated() {
            try click(CGPoint(x: frame.minX + frame.width * x, y: frame.midY), in: window)
            #expect(flips == index + 1)
        }
    }

    @Test func theKnobSitsOnTheCurrentMode() throws {
        /// The summed brightness of the switch's left and right halves.
        func halves(_ mode: AgentViewMode) throws -> (left: Double, right: Double) {
            let view = AgentViewSwitch(mode: mode, size: CGSize(width: 60, height: 28), foreground: .white) {}.background(.black)
            let image = try #require(ImageRenderer(content: view).cgImage)
            let bitmap = NSBitmapImageRep(cgImage: image)
            var sums = (left: 0.0, right: 0.0)
            for x in 0..<bitmap.pixelsWide {
                for y in 0..<bitmap.pixelsHigh {
                    let value = Double(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)?.redComponent ?? 0)
                    if x < bitmap.pixelsWide / 2 { sums.left += value } else { sums.right += value }
                }
            }
            return sums
        }
        let chat = try halves(.chat), terminal = try halves(.terminal)
        #expect(chat.left > terminal.left * 1.5)
        #expect(terminal.right > chat.right * 1.5)
    }

    @Test("@spec LAYOUT-1.23: When a change of mode publishes a notice, the application shall show it for about two and a half seconds under the header, announce it to VoiceOver, let clicks through to what is below it, and then dismiss it.")
    func theNoticeShowsBrieflyAndLetsClicksThrough() async throws {
        #expect(AgentViewNotice.lifetime == .milliseconds(2500))
        let name = "AgentViewSwitchTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = AgentViewStore(defaults: defaults)
        var announced: [String] = [], clicks = 0
        let (ends, end) = AsyncStream<Void>.makeStream()
        let window = try await window(
            Button { clicks += 1 } label: { Color.gray }.buttonStyle(.plain)
                .overlay(alignment: .top) {
                    AgentViewNotice(store: store, announce: { announced.append($0) }, sleep: { _ in for await _ in ends { return } })
                }, width: 400)
        defer { end.finish(); window.contentView = nil; window.close() }
        let host = try #require(window.contentView)
        #expect(announced.isEmpty)

        store.flip(focusedAgentHasChat: true)
        try await settle(window)
        #expect(accessibilityContainsText("All agents now open in Chat", in: host))
        #expect(announced == ["All agents now open in Chat"])
        let notice = try #require(accessibilityFrame("workspace.agentView.notice", in: host))
        try click(CGPoint(x: notice.midX, y: notice.midY), in: window)
        #expect(clicks == 1)

        end.yield()
        try await settle(window)
        #expect(store.notice == nil)
        #expect(!accessibilityContainsText("All agents now open in Chat", in: host))
    }

    @Test("@spec LAYOUT-2.377: The application shall draw the terminal drawer's button as a bottom panel, so that it does not look like the terminal side of the Agent view switch.")
    func theDrawerIconIsNotTheTerminalIcon() {
        #expect(TerminalDrawerIcon.symbol == "rectangle.bottomthird.inset.filled")
        #expect(TerminalDrawerIcon.symbol != AgentViewSwitch.terminalSymbol)
        #expect(NSImage(systemSymbolName: TerminalDrawerIcon.symbol, accessibilityDescription: nil) != nil)
    }
}
#endif
