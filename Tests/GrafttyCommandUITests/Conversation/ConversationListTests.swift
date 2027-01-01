#if os(macOS)
import AppKit
import GrafttyProtocol
import GrafttyTestSupport
import SwiftUI
import Testing
@testable import GrafttyCommandUI

@MainActor
struct ConversationListTests {
    private func host(_ model: ConversationModel, open: ConversationOpenRows? = nil) throws -> (window: NSWindow, list: ConversationListView) {
        let window = UnanimatedTestWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 800),
                                          styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: ConversationList(model: model, open: open) { part, _ in
            AnyView(Text(part.id).frame(maxWidth: .infinity, minHeight: 60, alignment: .topLeading))
        })
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        func find(_ view: NSView) -> ConversationListView? {
            view as? ConversationListView ?? view.subviews.lazy.compactMap(find).first
        }
        return (window, try #require(find(host)))
    }

    private func close(_ window: NSWindow) { window.orderOut(nil); window.close() }

    @Test func theLongSampleOpensAtItsEndWithFewRows() async throws {
        let model = ConversationModel(client: SampleConversation.long.client())
        await model.open()
        let (window, list) = try host(model)
        defer { close(window) }
        #expect(list.engine.parts.count > 1_000)
        #expect(list.engine.keptCells > 0 && list.engine.keptCells <= 60)
        #expect(list.contentView.bounds.maxY == list.documentView!.frame.height)
        #expect(model.follow == .latest)
    }

    @Test func theReadingPlaceSurvivesAnotherView() async throws {
        let model = ConversationModel(client: SampleConversation.long.client())
        await model.open()
        let first = try host(model)
        first.list.contentView.scroll(to: .init(x: 0, y: 5_000))
        let line = try #require(first.list.engine.readingLine)
        #expect(model.follow == .reading(rowID: line.rowID, offset: line.offset))
        close(first.window)

        let second = try host(model)
        defer { close(second.window) }
        let again = try #require(second.list.engine.readingLine)
        #expect(again.rowID == line.rowID)
        #expect(abs(again.offset - line.offset) <= 1)
    }

    @Test func openStepsAppearBelowTheirLine() async throws {
        let model = ConversationModel(client: SampleConversation.long.client())
        await model.open()
        let open = ConversationOpenRows()
        let (window, list) = try host(model, open: open)
        defer { close(window) }
        let steps = try #require(list.engine.parts.first { part in
            if case .steps(let group) = part.row.content { group.steps.count > 1_000 } else { false }
        })
        list.engine.scroll(to: steps.id, animated: false)
        let before = list.engine.parts.count
        open.toggle(steps.id, in: steps.id)
        for _ in 0 ..< 100 where list.engine.parts.count == before {
            try await Task.sleep(for: .milliseconds(10))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        #expect(list.engine.parts.count >= before + 50)
        #expect(list.engine.cellFrame(steps.id)?.minY == list.contentView.bounds.minY)
        #expect(list.engine.keptCells <= 60)
    }
}
#endif
