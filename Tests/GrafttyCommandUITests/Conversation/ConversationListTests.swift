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
        try host(ConversationList(model: model, open: open) { part, _ in
            AnyView(Text(part.id).frame(maxWidth: .infinity, minHeight: 60, alignment: .topLeading))
        })
    }

    private func host(_ view: ConversationList) throws -> (window: NSWindow, list: ConversationListView) {
        let window = UnanimatedTestWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 800),
                                          styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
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

    // MARK: Coming back

    private func reading(_ text: [String], readRowID: String?) async -> (ConversationModel, Commands) {
        let rows = text.enumerated().map { index, text in
            ConversationRow(id: "r\(index)", content: .message(.init(id: "r\(index)", actor: .agent, body: .message(.init(text: text)))))
        }
        let view = ConversationView(requests: [.init(id: "q", state: .done, origin: .user, rows: rows)])
        let page = ConversationPage(view: view, cursor: .init(binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"), sequence: 1, token: "t"), readRowID: readRowID)
        let commands = Commands()
        let model = ConversationModel(client: .init(open: { _ in .attached(page, AsyncStream { _ in }) },
                                                    perform: { await commands.add($0); return .accepted }))
        await model.open()
        return (model, commands)
    }

    private actor Commands {
        private(set) var all: [ConversationCommand] = []
        func add(_ command: ConversationCommand) { all.append(command) }
    }

    private func show(_ model: ConversationModel, isUsed: @escaping () -> Bool) throws -> (window: NSWindow, list: ConversationListView) {
        try host(ConversationList(model: model, isRead: { Int($0.dropFirst())! <= Int(model.readRowID!.dropFirst())! }, isUsed: { _ in isUsed() }) { part, _ in
            AnyView(Text(part.setting.startsNew ? "New" : part.id).frame(maxWidth: .infinity, minHeight: 60, alignment: .topLeading))
        })
    }

    @Test func opensAtTheFirstUnseenRow() async throws {
        let (model, _) = await reading((0 ..< 100).map { "Row \($0)" }, readRowID: "r39")
        let (window, list) = try show(model) { false }
        defer { close(window) }
        #expect(list.engine.readingLine?.rowID == "r40")
        #expect(list.engine.readingLine?.offset == 0)
        #expect(list.engine.parts.filter(\.setting.startsNew).map(\.id) == ["r40"])
    }

    @Test func opensAtTheEndWhenAllWasSeen() async throws {
        let (model, _) = await reading((0 ..< 100).map { "Row \($0)" }, readRowID: "r99")
        let (window, list) = try show(model) { false }
        defer { close(window) }
        #expect(list.engine.isFollowing)
        #expect(!list.engine.parts.contains { $0.setting.startsNew })
    }

    @Test(arguments: [(true, [ConversationCommand.read(rowID: "r54")]), (false, [])])
    func tellsTheHostWhatWasRead(isUsed: Bool, expected: [ConversationCommand]) async throws {
        let (model, commands) = await reading((0 ..< 100).map { "Row \($0)" }, readRowID: "r39")
        let (window, list) = try show(model) { isUsed }
        list.contentView.scroll(to: .init(x: 0, y: list.contentView.bounds.minY + 120))
        close(window)
        window.contentView = nil
        for _ in 0 ..< 20 where await commands.all.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        // 800 points show 13 whole rows from r42.
        #expect(await commands.all == expected)
    }
}
#endif
