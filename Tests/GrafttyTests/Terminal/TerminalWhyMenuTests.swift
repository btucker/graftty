import AppKit
import Testing
@testable import Graftty

@MainActor
struct TerminalWhyMenuTests {
    @Test func menuRequiresSelectionAndAgentAndWaitsForClick() throws {
        var selected: String?
        #expect(SurfaceNSView.whyMenuItem(selection: "  ", explain: { selected = $0 }) == nil)
        #expect(SurfaceNSView.whyMenuItem(selection: "word", explain: nil) == nil)
        let item = try #require(SurfaceNSView.whyMenuItem(selection: "selection", explain: { selected = $0 }))
        #expect(item.title == "Why?")
        #expect(selected == nil)
        let action = try #require(item.action)
        #expect(NSApplication.shared.sendAction(action, to: item.target, from: item))
        #expect(selected == "selection")
    }
}
