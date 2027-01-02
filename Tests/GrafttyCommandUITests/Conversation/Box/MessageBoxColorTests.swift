#if os(macOS)
import AppKit
import GrafttyProtocol
import GrafttyTestSupport
import SwiftUI
import Testing
@testable import GrafttyCommandUI

@MainActor struct MessageBoxColorTests {
    enum Words: CaseIterable { case use, done, openInTerminal, sendAgain, outlinedButton }

    /// On this gray, the blue of the user's words is too dark for the menus.
    private nonisolated static let theme = GhosttyThemeColors(backgroundRGB: .init(r: 0.25, g: 0.25, b: 0.25), foregroundRGB: .init(r: 1, g: 1, b: 1))

    @Test(arguments: Words.allCases) func wordsThatActHaveTheColorOfALink(words: Words) async throws {
        let palette = ConversationPalette(theme: Self.theme)
        #expect(!isNear(try components(palette.link), try components(palette.yours)))
        let host = NSHostingView(rootView: try await view(words).frame(width: 393, height: 300).background(Self.theme.background))
        let window = UnanimatedTestWindow(contentRect: .init(x: -10_000, y: -10_000, width: 393, height: 300), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.close() }
        let isDrawn = try await looksUntil(atMost: 100) {
            host.layoutSubtreeIfNeeded()
            return try draws(palette.link, in: host)
        }
        #expect(isDrawn)
    }

    private func view(_ words: Words) async throws -> AnyView {
        let style = MessageBoxStyle(theme: Self.theme, isPhone: words != .openInTerminal)
        switch words {
        case .use:
            return AnyView(try await box(style, outcome: .accepted) { $0.settings.suggestion = .init(text: "Go on", turnID: "t") }.0)
        case .sendAgain:
            let (box, model, sent) = try await box(style, outcome: .uncertain)
            model.draft.text = "Ship it"
            sent.send(in: model)
            return AnyView(box)
        case .done:
            return AnyView(MessageBoxMenuSheet(menu: .add(hasCommands: false, isPhone: true), style: style, pick: { _ in }, close: {}))
        case .openInTerminal:
            let commands = CommandMenu.all(.init(terminalOnlyCommands: [.init(name: "login", description: "Sign in")]), hasTerminal: true)
            return AnyView(MessageBoxMenuCard(menu: commands, highlighted: nil, style: style, maximumHeight: 280, pick: { _ in }))
        case .outlinedButton:
            return AnyView(MessageBoxOutlinedButton(title: "Restart", style: style, action: {}))
        }
    }

    private func box(_ style: MessageBoxStyle, outcome: ConversationOutcome,
                     _ change: (inout ConversationView) -> Void = { _ in }) async throws -> (MessageBox, ConversationModel, SentState) {
        var view = ConversationView(requests: [.init(id: "q", state: .done, origin: .user, rows: [])])
        change(&view)
        let page = ConversationPage(view: view, cursor: .init(binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"), sequence: 0, token: "t"))
        let model = ConversationModel(client: .init(open: { _ in .attached(page, AsyncStream { _ in }) }, perform: { _ in outcome })), sent = SentState()
        await model.open()
        return (MessageBox(model: model, sent: sent, style: style, agentName: "Claude"), model, sent)
    }

    private func draws(_ color: Color, in host: NSView) throws -> Bool {
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let image = try #require(bitmap.cgImage), wanted = try components(color), red = wanted[0], green = wanted[1], blue = wanted[2]
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let isDrawn = pixels.withUnsafeMutableBytes { bytes in
            let context = CGContext(data: bytes.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            context?.draw(image, in: .init(x: 0, y: 0, width: image.width, height: image.height))
            return context != nil
        }
        try #require(isDrawn)
        return pixels.withUnsafeBufferPointer { pixels in
            var index = 0
            while index < pixels.count {
                if abs(Int(pixels[index]) - red) <= 3, abs(Int(pixels[index + 1]) - green) <= 3, abs(Int(pixels[index + 2]) - blue) <= 3 { return true }
                index += 4
            }
            return false
        }
    }

    private func components(_ color: Color) throws -> [Int] {
        let color = try #require(NSColor(color).usingColorSpace(.sRGB))
        return [color.redComponent, color.greenComponent, color.blueComponent].map { Int(($0 * 255).rounded()) }
    }

    private func isNear(_ first: [Int], _ second: [Int]) -> Bool { zip(first, second).allSatisfy { abs($0 - $1) <= 3 } }
}
#endif
