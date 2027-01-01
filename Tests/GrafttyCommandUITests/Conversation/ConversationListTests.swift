#if os(macOS)
import AppKit
import GrafttyProtocol
import GrafttyTestSupport
import SwiftUI
import Testing
@testable import GrafttyCommandUI

@MainActor @Observable private final class ShownConversation {
    var model: ConversationModel
    init(_ model: ConversationModel) { self.model = model }
}

private struct SwitchingList: View {
    let shown: ShownConversation
    var body: some View {
        ConversationList(model: shown.model) { part, _ in AnyView(Text(part.id).frame(maxWidth: .infinity, minHeight: 60, alignment: .topLeading)) }
    }
}

@MainActor
struct ConversationListTests {
    private func host(_ model: ConversationModel, open: ConversationOpenRows? = nil) throws -> (window: NSWindow, list: ConversationListView) {
        try host(ConversationList(model: model, open: open) { part, _ in
            AnyView(Text(part.id).frame(maxWidth: .infinity, minHeight: 60, alignment: .topLeading))
        })
    }

    private func host(_ view: some View) throws -> (window: NSWindow, list: ConversationListView) {
        let window = UnanimatedTestWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 800),
                                          styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        return (window, try #require(list(in: host)))
    }

    private func list(in view: NSView) -> ConversationListView? {
        view as? ConversationListView ?? view.subviews.lazy.compactMap { list(in: $0) }.first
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

    /// Opens with one request of these rows, and then shows what `send` gives.
    private func model(_ rows: [ConversationRow], state: ConversationRequestState = .done, moments: [ConversationMoment] = [],
                       earlier: String? = nil, readRowID: String? = nil, asked: Asked = .init()) async -> (model: ConversationModel, send: (ConversationRequestChange) -> Void) {
        let (updates, continuation) = AsyncStream<ConversationUpdate>.makeStream()
        let page = ConversationPage(view: .init(requests: [.init(id: "q", state: state, origin: .user, rows: rows)], moments: moments),
                                    cursor: .init(binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"), sequence: 1, token: "t"),
                                    earlier: earlier, readRowID: readRowID)
        let model = ConversationModel(client: .init(open: { _ in .attached(page, updates) }, perform: { _ in .accepted }, earlier: { await asked.add($0); return nil }))
        await model.open()
        var sequence = 1
        return (model, { sequence += 1; continuation.yield(.init(sequence: sequence, change: .init(requests: [$0]))) })
    }

    private actor Asked {
        private(set) var all: [String] = []
        private var isHeld: Bool
        private var waiting: [CheckedContinuation<Void, Never>] = []
        init(isHeld: Bool = false) { self.isHeld = isHeld }
        func add(_ page: String) async {
            all.append(page)
            if isHeld { await withCheckedContinuation { waiting.append($0) } }
        }
        func release() {
            isHeld = false
            waiting.forEach { $0.resume() }
            waiting = []
        }
    }

    private func text(_ id: String) -> ConversationRow { .init(id: id, content: .message(.init(id: id, actor: .agent, body: .message(.init(text: id))))) }

    private func wait(in window: NSWindow, until isDone: () -> Bool) async throws {
        for _ in 0 ..< 200 where !isDone() {
            try await Task.sleep(for: .milliseconds(10))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        #expect(isDone())
    }

    private func step(_ state: ConversationStep.State) -> ConversationRecord {
        .init(id: "s", actor: .agent, body: .step(.init(tool: "Bash", outputBytes: 9, state: state)))
    }

    @MainActor private final class Output { var text = "" }

    @Test func aStepOpenedWhileItRanShowsAllOfItsOutputOnceItEnds() async throws {
        let (model, send) = await model([.init(id: "s", content: .steps(.init(steps: [step(.running)], isCurrent: true)))], state: .working)
        let open = ConversationOpenRows(), output = Output()
        output.text = "first"
        let (window, _) = try host(model, open: open)
        defer { close(window) }
        open.toggle("s", in: "s")
        open.toggleStep(step(.running), in: "s#1") { _, offset in Data(output.text.utf8).dropFirst(offset) }
        for _ in 0 ..< 20 {
            try await Task.sleep(for: .milliseconds(10))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        output.text = "first\nlast"
        send(.init(id: "q", state: .working, origin: .user, rows: [.steps(rowID: "s", upserted: [step(.finished)], group: .init(steps: [], isCurrent: true))]))
        try await wait(in: window) { open.outputs["s"]?.copyText == "first\nlast" }
    }

    @Test func outputThatArrivesInAShortConversationGrowsDownFromItsStep() async throws {
        let (model, _) = await model([text("a"), .init(id: "s", content: .steps(.init(steps: [step(.finished)])))])
        let open = ConversationOpenRows(), lines = (0 ..< 2_000).map { "line \($0)" }.joined(separator: "\n")
        let (window, list) = try host(model, open: open)
        defer { close(window) }
        open.toggle("s", in: "s")
        try await wait(in: window) { list.engine.parts.count == 3 }
        open.toggleStep(step(.finished), in: "s#1") { _, offset in
            if offset == 0 { try? await Task.sleep(for: .milliseconds(100)) }
            return Data(lines.utf8).dropFirst(offset)
        }
        try await wait(in: window) { list.engine.parts.count > 20 }
        #expect(list.contentView.bounds.minY == 0)
    }

    @Test func anotherConversationInTheSamePlaceHasItsOwnReadingPlace() async throws {
        let first = await model((0 ..< 100).map { text("a\($0)") }).model, second = await model((0 ..< 100).map { text("b\($0)") }).model
        second.follow = .reading(rowID: "b40", offset: 0)
        let shown = ShownConversation(first)
        let (window, list) = try host(SwitchingList(shown: shown))
        defer { close(window) }
        list.engine.scroll(to: "a20", animated: false)
        #expect(first.follow == .reading(rowID: "a20", offset: 0))
        shown.model = second
        func current() -> ConversationListView? { self.list(in: window.contentView!) }
        try await wait(in: window) { current()?.engine.readingLine?.rowID.hasPrefix("b") == true }
        let other = try #require(current())
        #expect(other.engine.readingLine?.rowID == "b40")
        other.engine.scroll(to: "b10", animated: false)
        #expect(second.follow == .reading(rowID: "b10", offset: 0))
        #expect(first.follow == .reading(rowID: "a20", offset: 0))
    }

    @Test func aReadingPlaceThatFoldedIsNowItsStepsLine() async throws {
        let note = ConversationRecord(id: "note", actor: .agent, body: .message(.init(text: "note")))
        let rows = (0 ..< 40).map { text("a\($0)") } + [.init(id: "s", content: .steps(.init(steps: [step(.finished)], notes: [note])))] + (40 ..< 80).map { text("a\($0)") }
        let asked = Asked(), model = await model(rows, earlier: "more", asked: asked).model
        model.follow = .reading(rowID: "note", offset: 20)
        let (window, list) = try host(model)
        defer { close(window) }
        #expect(list.engine.readingLine?.rowID == "s")
        #expect(list.engine.readingLine?.offset == 0)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await asked.all.isEmpty)
    }

    @Test func leavesRoomForWhatCoversItsEnd() async throws {
        let rows = (0 ..< 20).map { text("a\($0)") }
        func shown(covered: CGFloat) async throws -> (window: NSWindow, list: ConversationListView) {
            let list = ConversationList(model: await model(rows).model) { part, _ in
                AnyView(Text(part.id).frame(maxWidth: .infinity, minHeight: 60, alignment: .topLeading))
            }
            return try host(list.environment(\.conversationBottomInset, covered))
        }
        let whole = try await shown(covered: 0)
        defer { close(whole.window) }
        let covered = try await shown(covered: 120)
        defer { close(covered.window) }
        #expect(covered.list.documentView!.frame.height == whole.list.documentView!.frame.height + 120)
        #expect(covered.list.contentView.bounds.maxY == covered.list.documentView!.frame.height)
    }

    @Test("""
    @spec CHAT-4.48: When the reader scrolls back in a conversation, the application shall know how far the reader went from the end, and a question that appears or changes its height shall not change that distance.
    """)
    func knowsHowFarTheReaderScrolledBack() async throws {
        let readBack = ConversationReadBack()
        var drawn = 0
        let (model, send) = await model((0 ..< 40).map { text("a\($0)") }, state: .working)
        func list(covered: CGFloat) -> some View {
            ConversationList(model: model) { part, _ in
                if part.id == "a30" { drawn += 1 }
                return AnyView(Text(part.id).frame(maxWidth: .infinity, minHeight: 60, alignment: .topLeading))
            }
            .environment(readBack).environment(\.conversationBottomInset, covered)
        }
        let (window, view) = try host(AnyView(list(covered: 0)))
        defer { close(window) }
        let host = try #require(window.contentView as? NSHostingView<AnyView>)
        #expect(readBack.distance == 0)
        let end = view.contentView.bounds.minY
        view.contentView.scroll(to: .init(x: 0, y: end - 200))
        #expect(readBack.distance == 200)
        let drawnBefore = drawn
        view.contentView.scroll(to: .init(x: 0, y: end - 150))
        #expect(readBack.distance == 150)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        #expect(drawn == drawnBefore, "Scrolling redraws no row")

        host.rootView = AnyView(list(covered: 120))
        host.layoutSubtreeIfNeeded()
        #expect(view.engine.isFollowing == false)
        #expect(readBack.distance == 150, "A question that appears is no reading back")

        send(.init(id: "q", state: .working, origin: .user, rows: [.upsert(text("new"), after: "a39")]))
        try await wait(in: window) { view.engine.parts.contains { $0.id == "new" } }
        #expect(readBack.distance == 210, "The latest text is one row further down")

        view.engine.scrollToEnd(animated: false)
        #expect(readBack.distance == 0)
        let coveredEnd = view.contentView.bounds.minY
        view.contentView.scroll(to: .init(x: 0, y: coveredEnd - 61))
        #expect(readBack.distance == 61, "Reading back starts at the end that the question leaves")
        host.rootView = AnyView(list(covered: 40))
        host.layoutSubtreeIfNeeded()
        #expect(readBack.distance == 61, "A question that makes room is no reading back")
    }

    // MARK: Earlier messages

    /// A hundred requests of one row, in pages of 30 that start at the newest. Opening again continues from there,
    /// or gets the newest page of `countAfterReopening` requests.
    private func paged(readRowID: String? = nil, asked: Asked, commands: Commands = .init(), loads: Bool = true,
                       updates: AsyncStream<ConversationUpdate> = AsyncStream { _ in }, countAfterReopening: Int? = nil) async -> ConversationModel {
        @Sendable func page(before end: Int) -> ConversationPage {
            let start = max(0, end - 30)
            let requests = (start ..< end).map { index in
                ConversationRequest(id: "q\(index)", state: .done, origin: .agent, rows: [
                    .init(id: "r\(index)", content: .message(.init(id: "r\(index)", actor: .agent, body: .message(.init(text: "Row \(index)"))))),
                ])
            }
            return .init(view: .init(requests: requests), cursor: .init(binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"), sequence: 1, token: "t"),
                         earlier: start == 0 ? nil : "\(start)", readRowID: readRowID)
        }
        let model = ConversationModel(client: .init(open: { cursor in
                                                        guard cursor != nil else { return .attached(page(before: 100), updates) }
                                                        return countAfterReopening.map { .attached(page(before: $0), AsyncStream { _ in }) } ?? .resumed(AsyncStream { _ in })
                                                    },
                                                    perform: { await commands.add($0); return .accepted },
                                                    earlier: { await asked.add($0); return loads ? page(before: Int($0)!) : nil }))
        await model.open()
        return model
    }

    @Test func comingNearTheStartLoadsEarlierMessagesOnce() async throws {
        let asked = Asked(), model = await paged(asked: asked)
        let (window, list) = try host(model)
        defer { close(window) }
        #expect(await asked.all.isEmpty)
        list.engine.scroll(to: "r70", offset: 10, animated: false)
        let line = try #require(list.engine.readingLine)
        try await wait(in: window) { list.engine.parts.count == 60 }
        #expect(await asked.all == ["70"])
        #expect(list.engine.readingLine?.rowID == line.rowID)
        #expect(list.engine.readingLine?.offset == line.offset)
    }

    @Test("""
    @spec CHAT-4.47: If the last row the user read is not loaded when a conversation opens, then the application shall load the conversation back to it and only then show what is new and report what was read.
    """)
    func loadsBackToWhatWasRead() async throws {
        let asked = Asked(), commands = Commands(), model = await paged(readRowID: "r15", asked: asked, commands: commands)
        let (window, list) = try show(model) { true }
        defer { close(window) }
        try await wait(in: window) { list.engine.readingLine?.rowID == "r16" }
        #expect(list.engine.readingLine?.offset == 0)
        #expect(list.engine.parts.filter(\.setting.startsNew).map(\.id) == ["r16"])
        for _ in 0 ..< 400 where await commands.all.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        // 800 points show 13 whole rows.
        #expect(await commands.all.first == .read(rowID: "r28"))
    }

    @Test func loadingBackHidesAndMovesNothing() async throws {
        let asked = Asked(isHeld: true), model = await paged(readRowID: "r15", asked: asked)
        let (window, list) = try show(model) { false }
        defer { close(window) }
        for _ in 0 ..< 200 where await asked.all.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await asked.all == ["70"])
        #expect(list.engine.parts.map(\.id) == (70 ..< 100).map { "r\($0)" }, "The newest page does not wait")
        #expect(list.contentView.bounds.maxY == list.documentView!.frame.height)
        list.contentView.scroll(to: .init(x: 0, y: 895))
        let line = try #require(list.engine.readingLine)
        await asked.release()
        try await wait(in: window) { list.engine.parts.filter(\.setting.startsNew).map(\.id) == ["r16"] }
        #expect(list.engine.readingLine?.rowID == line.rowID)
        #expect(list.engine.readingLine?.offset == line.offset)
    }

    @Test func aConnectionLostWhileLoadingBackLeavesThePageAtItsEnd() async throws {
        let (updates, continuation) = AsyncStream<ConversationUpdate>.makeStream()
        let asked = Asked(isHeld: true), commands = Commands()
        let model = await paged(readRowID: "r15", asked: asked, commands: commands, updates: updates)
        let (window, list) = try show(model) { true }
        for _ in 0 ..< 200 where await asked.all.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        continuation.finish()
        try await wait(in: window) { model.connection == .lost }
        await asked.release()
        for _ in 0 ..< 5 {
            try await Task.sleep(for: .milliseconds(10))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        await model.open()
        try await wait(in: window) { list.engine.parts.filter(\.setting.startsNew).map(\.id) == ["r16"] }
        #expect(list.engine.isFollowing, "The reader can already read there")
        close(window)
        window.contentView = nil
        for _ in 0 ..< 20 where await commands.all.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await commands.all.isEmpty, "Nobody saw the rows from r16 on")
    }

    @Test func whatCameDuringALostConnectionIsNewAndNotRead() async throws {
        let (updates, continuation) = AsyncStream<ConversationUpdate>.makeStream()
        let asked = Asked(), commands = Commands()
        let model = await paged(readRowID: "r99", asked: asked, commands: commands, updates: updates, countAfterReopening: 200)
        let (window, list) = try show(model) { true }
        #expect(list.engine.isFollowing)
        continuation.finish()
        try await wait(in: window) { model.connection == .lost }
        await model.open()
        try await wait(in: window) { list.engine.parts.filter(\.setting.startsNew).map(\.id) == ["r100"] }
        #expect(await asked.all == ["170", "140", "110"])
        #expect(list.engine.isFollowing, "The page does not move")
        close(window)
        window.contentView = nil
        for _ in 0 ..< 20 where await commands.all.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await commands.all.isEmpty, "Nobody saw the rows from r100 on")
    }

    @Test func findingWhatWasReadDoesNotEndAJump() async throws {
        let place = ConversationPlace(), asked = Asked(isHeld: true), model = await paged(readRowID: "r45", asked: asked)
        let (window, list) = try host(model, place)
        defer { close(window) }
        place.go(to: .init(id: "early-moment", rowID: "r25", at: nil, title: "Early"))
        await asked.release()
        try await wait(in: window) {
            list.engine.finishGlide()
            return list.engine.distanceFromTop(of: "r25") == ConversationMetrics.roomAboveMoment
        }
        #expect(place.chosenMomentID == "early-moment")
        #expect(list.engine.parts.filter(\.setting.startsNew).map(\.id) == ["r46"])
    }

    @Test(arguments: [("r15", false), ("gone", true)])
    func staysAtTheEndWhenWhatWasReadCannotLoad(readRowID: String, loads: Bool) async throws {
        let asked = Asked(), commands = Commands(), model = await paged(readRowID: readRowID, asked: asked, commands: commands, loads: loads)
        let (window, list) = try show(model) { true }
        defer { close(window) }
        for _ in 0 ..< 400 where await commands.all.isEmpty {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await asked.all == (loads ? ["70", "40", "10"] : ["70"]))
        #expect(await commands.all == [.read(rowID: "r99")])
        #expect(list.engine.isFollowing)
        #expect(!list.engine.parts.contains { $0.setting.startsNew })
    }

    @Test(arguments: [true, false]) func aMomentInAnEarlierPartIsLoadedOrNotChosen(loads: Bool) async throws {
        let place = ConversationPlace(), asked = Asked(), model = await paged(asked: asked, loads: loads)
        let (window, list) = try host(model, place)
        defer { close(window) }
        place.go(to: .init(id: "early-moment", rowID: "r25", at: nil, title: "Early"))
        #expect(place.chosenMomentID == "early-moment")
        try await wait(in: window) {
            list.engine.finishGlide()
            return loads ? list.engine.distanceFromTop(of: "r25") == ConversationMetrics.roomAboveMoment : place.chosenMomentID == nil
        }
        #expect(place.chosenMomentID == (loads ? "early-moment" : nil))
        #expect(place.momentID == (loads ? "early-moment" : nil))
        #expect(Array(await asked.all.prefix(2)) == (loads ? ["70", "40"] : ["70"]))
    }

    // MARK: Key moments

    private func hostWithMoments(_ place: ConversationPlace, readRowID: String? = nil) async throws -> (window: NSWindow, list: ConversationListView, moments: [ConversationMoment]) {
        let moments = ["a10", "a50", "a90"].map { ConversationMoment(id: $0 + "-moment", rowID: $0, at: nil, title: $0) }
        let model = await model((0 ..< 100).map { text("a\($0)") }, moments: moments, readRowID: readRowID).model
        let (window, list) = try host(model, place)
        return (window, list, moments)
    }

    private func host(_ model: ConversationModel, _ place: ConversationPlace) throws -> (window: NSWindow, list: ConversationListView) {
        try host(ConversationList(model: model, place: place, isUsed: { _ in false }) { part, _ in
            AnyView(Text(part.id).frame(maxWidth: .infinity, minHeight: 60, alignment: .topLeading))
        })
    }

    @Test func openingAtWhatIsNewShowsTheMomentThere() async throws {
        let place = ConversationPlace()
        let (window, list, _) = try await hostWithMoments(place, readRowID: "a39")
        defer { close(window) }
        #expect(list.engine.readingLine?.rowID == "a40")
        #expect(place.momentID == "a10-moment")
    }

    @Test func aJumpThatTheReaderStopsHasNotArrived() async throws {
        let place = ConversationPlace()
        let (window, list, moments) = try await hostWithMoments(place)
        defer { close(window) }
        list.engine.reduceMotion = false
        place.go(to: moments[0])
        #expect(list.engine.isGliding)
        list.contentView.scroll(to: .init(x: 0, y: 3_200))
        #expect(place.markedRowID == nil)
        #expect(place.momentID == "a50-moment")
    }

    @Test func onlyTheReaderEndsAChoice() async throws {
        let place = ConversationPlace()
        let (window, list, moments) = try await hostWithMoments(place)
        defer { close(window) }
        list.engine.reduceMotion = true
        place.go(to: moments[1])
        #expect(place.chosenMomentID == "a50-moment")
        list.engine.setBottomInset(200)
        list.engine.setBottomInset(40)
        window.setContentSize(.init(width: window.frame.width - 60, height: window.frame.height - 60))
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(place.chosenMomentID == "a50-moment", "A folding question or a smaller window is no scroll")
        list.contentView.scroll(to: .init(x: 0, y: list.contentView.bounds.minY + 5))
        #expect(place.momentID == "a50-moment")
        #expect(place.chosenMomentID == nil)
    }

    @Test func newTextThatMovesThePageEndsTheChoice() async throws {
        let place = ConversationPlace(), moment = ConversationMoment(id: "late-moment", rowID: "a95", at: nil, title: "Late")
        let (model, send) = await model((0 ..< 100).map { text("a\($0)") }, state: .working, moments: [moment])
        let (window, list) = try host(model, place)
        defer { close(window) }
        list.engine.scroll(to: "a10", animated: false)
        list.engine.reduceMotion = true
        place.go(to: moment)
        #expect(list.engine.isFollowing, "The moment is on the last page")
        list.engine.setBottomInset(40)
        #expect(place.chosenMomentID == "late-moment", "A question that appears is no new text")
        list.engine.setBottomInset(0)
        #expect(place.chosenMomentID == "late-moment")
        send(.init(id: "q", state: .working, origin: .user, rows: [.upsert(text("a100"), after: "a99")]))
        try await wait(in: window) { place.chosenMomentID == nil }
        #expect(place.momentID == nil)
        #expect(list.engine.isFollowing)
    }

    @Test func goingElsewhereDuringAJumpEndsTheChoice() async throws {
        let leaves: [(ConversationListView) throws -> Void] = [
            { $0.engine.scrollToStart() },
            { try #require($0.documentView?.accessibilityChildren()?[20] as? NSAccessibilityElement).setAccessibilityFocused(true) },
        ]
        for leave in leaves {
            let place = ConversationPlace()
            let (window, list, moments) = try await hostWithMoments(place)
            defer { close(window) }
            list.engine.reduceMotion = false
            place.go(to: moments[1])
            #expect(list.engine.isGliding)
            try leave(list)
            list.engine.finishGlide()
            #expect(place.chosenMomentID == nil)
            #expect(place.markedRowID == nil)
            #expect(place.momentID == "a10-moment")
        }
    }

    @Test func aMomentWhoseRowCannotBeLoadedIsNotShown() async throws {
        let place = ConversationPlace()
        let (window, list, _) = try await hostWithMoments(place)
        defer { close(window) }
        place.go(to: .init(id: "gone-moment", rowID: "gone", at: nil, title: "gone"))
        #expect(place.chosenMomentID == nil)
        list.contentView.scroll(to: .init(x: 0, y: 3_200))
        #expect(place.markedRowID == nil)
        #expect(place.momentID == "a50-moment")
    }

    @Test func comingBackToTheChosenMomentKeepsTheChoice() async throws {
        let place = ConversationPlace(), moments = ["a50", "a51"].map { ConversationMoment(id: $0 + "-moment", rowID: $0, at: nil, title: $0) }
        let model = await model((0 ..< 100).map { text("a\($0)") }, moments: moments).model
        let first = try host(model, place)
        first.list.engine.reduceMotion = true
        place.go(to: moments[0])
        close(first.window)
        let second = try host(model, place)
        defer { close(second.window) }
        #expect(second.list.engine.distanceFromTop(of: "a50") == ConversationMetrics.roomAboveMoment)
        #expect(place.chosenMomentID == "a50-moment")
        #expect(place.momentID == "a50-moment", "The next moment is just below")
    }

    @Test func openingAtWhatIsNewEndsAnEarlierChoice() async throws {
        let place = ConversationPlace()
        let first = try await hostWithMoments(place)
        first.list.engine.reduceMotion = true
        place.go(to: first.moments[0])
        #expect(place.chosenMomentID == "a10-moment")
        close(first.window)
        let second = try await hostWithMoments(place, readRowID: "a39")
        defer { close(second.window) }
        #expect(second.list.engine.readingLine?.rowID == "a40")
        #expect(place.momentID == "a10-moment")
        #expect(place.chosenMomentID == nil)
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
        try host(ConversationList(model: model, isUsed: { _ in isUsed() }) { part, _ in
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
