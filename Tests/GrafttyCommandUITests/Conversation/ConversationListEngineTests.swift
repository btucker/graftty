#if os(macOS)
import AppKit
import GrafttyProtocol
import GrafttyTestSupport
import SwiftUI
import Testing
@testable import GrafttyCommandUI

@MainActor @Observable private final class Box { var height: CGFloat = 50 }

private struct Growing: View {
    let box: Box
    var body: some View { Color.red.frame(height: box.height) }
}

@MainActor private final class Lives { var started = 0 }

/// Counts how often SwiftUI builds it from nothing.
private struct Living: View {
    @MainActor private final class Life { init(_ lives: Lives) { lives.started += 1 } }
    let text: String
    let lives: Lives
    @State private var life: Life?
    var body: some View { Text(text).onAppear { if life == nil { life = Life(lives) } } }
}

@MainActor
struct ConversationListEngineTests {
    @MainActor private final class Redraws { var counts: [String: Int] = [:] }

    private struct Line: View {
        let id: String
        let text: String
        let redraws: Redraws
        var body: some View {
            redraws.counts[id, default: 0] += 1
            return Text(text).frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 18)
        }
    }

    @MainActor private final class Fixture {
        let window: NSWindow
        let list: ConversationListView
        let redraws = Redraws()
        var rows: [ConversationRow]
        var engine: ConversationListEngine { list.engine }

        init(_ count: Int = 400, width: CGFloat = 600) {
            rows = (0 ..< count).map { Fixture.row("r\($0)", words: 5 + ($0 * 37) % 160) }
            window = UnanimatedTestWindow(contentRect: .init(x: -10_000, y: -10_000, width: width, height: 800),
                                          styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            list = ConversationListView(motion: .init(duration: 0.2, longJump: 400))
            list.frame = window.contentView!.bounds
            list.autoresizingMask = [.width, .height]
            window.contentView!.addSubview(list)
            window.orderFront(nil)
            engine.spokenText = { ConversationSpokenText.text($0, agentName: "Claude") }
            engine.render = { [redraws] part in
                guard case .message(let record) = part.row.content, case .message(let message) = record.body else { return AnyView(EmptyView()) }
                return AnyView(Line(id: part.id, text: message.text, redraws: redraws))
            }
            show()
        }

        static func row(_ id: String, words: Int) -> ConversationRow {
            .init(id: id, content: .message(.init(id: id, actor: .agent, body: .message(.init(text: String(repeating: "word ", count: words))))))
        }

        func show() { engine.show(rows.flatMap { ConversationPart.parts(of: $0, isOpen: false) }); settle() }
        func settle() { window.contentView!.layoutSubtreeIfNeeded(); list.layoutSubtreeIfNeeded() }
        func close() { window.orderOut(nil); window.close() }

        /// Scrolls the way a reader's wheel does: the clip view moves, and nobody told the engine.
        func read(to y: CGFloat) { list.contentView.scroll(to: .init(x: 0, y: y)); settle() }
        var top: CGFloat { list.contentView.bounds.minY }
        var end: CGFloat { list.documentView!.frame.height - list.contentView.bounds.height }

        func topOnScreen(_ id: String) -> CGFloat? { engine.cellFrame(id).map { $0.minY - top } }
        var middleRow: String { engine.shownIDs.min { abs(topOnScreen($0)! - 300) < abs(topOnScreen($1)! - 300) }! }

        func press(_ key: NSEvent.SpecialKey? = nil, characters: String? = nil, flags: NSEvent.ModifierFlags = []) throws {
            let text = characters ?? String(key!.unicodeScalar)
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: 0))
            list.keyDown(with: event)
            engine.finishGlide()
            settle()
        }
    }

    @Test("""
    @spec CHAT-4.1: While someone reads earlier text, the conversation shall not move when text arrives.
    """)
    func theReadingLineStaysStill() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        fixture.read(to: 9_000)
        let id = fixture.middleRow
        let start = try #require(fixture.topOnScreen(id))
        for index in 0 ..< 200 {
            fixture.rows[399] = Fixture.row("r399", words: 10 + index)
            fixture.show()
            #expect(fixture.topOnScreen(id) == start)
        }
    }

    @Test func earlierRowsThatGrowOrArriveDoNotMoveThePage() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        fixture.read(to: 9_000)
        let id = fixture.middleRow
        let start = try #require(fixture.topOnScreen(id))
        let first = try #require(fixture.rows.firstIndex { $0.id == fixture.engine.shownIDs.first })
        for offset in 0 ..< 10 {
            fixture.rows[first - offset] = Fixture.row(fixture.rows[first - offset].id, words: 400)
            fixture.show()
            #expect(fixture.topOnScreen(id) == start)
        }
        fixture.rows = (0 ..< 50).map { Fixture.row("earlier\($0)", words: 90) } + fixture.rows
        fixture.show()
        #expect(fixture.topOnScreen(id) == start)
    }

    @Test func scrollingUpThroughUnmeasuredRowsMovesExactlyAsFarAsTheReaderDid() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        for _ in 0 ..< 200 {
            let id = fixture.middleRow
            let before = try #require(fixture.topOnScreen(id))
            fixture.read(to: fixture.top - 40)
            #expect(fixture.topOnScreen(id) == before + 40)
        }
    }

    @Test("""
    @spec CHAT-4.3: While the conversation is at its end, the application shall keep the latest text in view until the reader scrolls away, and again only once the reader is back at the very end.
    """)
    func onlyTheReaderEndsFollowing() {
        let fixture = Fixture()
        defer { fixture.close() }
        func grow(_ words: Int) { fixture.rows[399] = Fixture.row("r399", words: words); fixture.show() }
        #expect(fixture.top == fixture.end)
        for words in stride(from: 50, to: 900, by: 50) { grow(words); #expect(fixture.top == fixture.end) }
        fixture.window.setContentSize(.init(width: 420, height: 700))
        fixture.settle()
        #expect(fixture.top == fixture.end)

        fixture.read(to: fixture.end - 30)
        let held = fixture.top
        grow(1_200)
        #expect(fixture.top == held)
        fixture.read(to: fixture.end - 5)
        grow(1_400)
        #expect(fixture.top < fixture.end - 5)
        fixture.read(to: fixture.end)
        grow(1_600)
        #expect(fixture.top == fixture.end)
    }

    @Test("""
    @spec CHAT-4.4: When the width of the conversation changes, the application shall keep the line being read where it is.
    """)
    func aResizeKeepsTheReadingLine() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        fixture.read(to: 9_000)
        let line = try #require(fixture.engine.readingLine)
        let start = try #require(fixture.topOnScreen(line.rowID))
        for width in stride(from: 590, through: 320, by: -30) {
            fixture.window.setContentSize(.init(width: CGFloat(width), height: 800))
            fixture.settle()
            #expect(fixture.topOnScreen(line.rowID) == start)
        }
    }

    @Test("""
    @spec CHAT-4.5: While a conversation of 10,000 entries is loaded, the application shall keep at most 60 rows and redraw only the row whose text changed.
    """)
    func keepsFewRowsAndRedrawsOne() {
        let fixture = Fixture(2_500)
        defer { fixture.close() }
        var most = fixture.engine.keptCells
        for _ in 0 ..< 100 { fixture.read(to: fixture.top - 300); most = max(most, fixture.engine.keptCells) }
        #expect(most <= 60)
        fixture.read(to: fixture.end)
        let before = fixture.redraws.counts
        fixture.rows[2_499] = Fixture.row("r2499", words: 300)
        fixture.show()
        let redrawn = fixture.redraws.counts.filter { $0.value != before[$0.key] }
        #expect(Array(redrawn.keys) == ["r2499"])
    }

    @Test func jumpsLandOnTheirRow() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        for index in 0 ..< 20 {
            let id = "r\((index * 137 + 41) % 380)"
            fixture.engine.scroll(to: id, animated: false)
            fixture.settle()
            #expect(fixture.topOnScreen(id) == 0)
        }
    }

    @Test("""
    @spec CHAT-4.6: When someone goes to a passage more than 400 points away, the application shall start 400 points from it and glide there, and stop at once when they scroll by hand.
    """)
    func aLongJumpStartsNearbyAndYieldsToTheReader() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        fixture.engine.scroll(to: "r100", animated: true, now: 10)
        fixture.settle()
        #expect(fixture.engine.topOfRow("r100")! - fixture.top == -400)
        fixture.engine.glide(now: 10.1)
        let halfway = try #require(fixture.engine.topOfRow("r100")) - fixture.top
        #expect(halfway > -200 && halfway < 0)
        fixture.engine.glide(now: 10.21)
        #expect(fixture.topOnScreen("r100") == 0)
        #expect(!fixture.engine.isGliding)

        fixture.engine.scroll(to: "r300", animated: true, now: 20)
        fixture.engine.glide(now: 20.05)
        fixture.read(to: fixture.top - 10)
        let held = fixture.top
        #expect(!fixture.engine.isGliding)
        fixture.engine.glide(now: 20.2)
        #expect(fixture.top == held)
    }

    @Test func whatSomeoneOpensGrowsDownFromWhereItIs() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let box = Box(), plain = fixture.engine.render
        fixture.engine.render = { $0.id == "r200" ? AnyView(Growing(box: box)) : plain($0) }
        fixture.engine.redrawAll()
        fixture.engine.scroll(to: "r200", animated: false)
        // Cut by the top edge, where the list would otherwise hold the row below still.
        fixture.read(to: fixture.top + 20)
        let start = try #require(fixture.topOnScreen("r200"))
        fixture.engine.show(fixture.engine.parts, holding: "r200")
        box.height = 500
        for _ in 0 ..< 50 where fixture.engine.cellFrame("r200")?.height != 500 {
            RunLoop.main.run(until: .now + 0.01)
            fixture.settle()
        }
        #expect(fixture.engine.cellFrame("r200")?.height == 500)
        #expect(fixture.topOnScreen("r200") == start)
    }

    @Test func aGlideToARowThatCannotReachTheTopMovesTheWholeWay() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        fixture.read(to: fixture.end - 300)
        fixture.engine.scroll(to: "r399", animated: true, now: 10)
        #expect(abs(fixture.top - (fixture.end - 300)) < 1)
        fixture.engine.glide(now: 10.1)
        #expect(fixture.top > fixture.end - 300 && fixture.top < fixture.end - 1)
        fixture.engine.glide(now: 10.21)
        #expect(fixture.top == fixture.end)
    }

    @Test func aJumpToARowThatIsNotLoadedEndsWhenTheReaderGoesElsewhere() throws {
        let leaves: [(Fixture) throws -> Void] = [{ try $0.press(.pageUp) }, { $0.engine.scrollToEnd(animated: false) }, { $0.read(to: $0.top - 40) }]
        for leave in leaves {
            let fixture = Fixture()
            defer { fixture.close() }
            fixture.engine.loadEarlier = {}
            fixture.engine.scroll(to: "earlier3", animated: true)
            try leave(fixture)
            let id = fixture.middleRow, before = try #require(fixture.topOnScreen(id))
            fixture.rows = (0 ..< 50).map { Fixture.row("earlier\($0)", words: 90) } + fixture.rows
            fixture.show()
            #expect(fixture.topOnScreen(id) == before)
            #expect(!fixture.engine.isGliding)
        }
    }

    @Test func aJumpBeforeTheListHasASizeHappensOnceItHas() throws {
        let fixture = Fixture(400, width: 0)
        defer { fixture.close() }
        #expect(fixture.engine.distanceFromTop(of: "r200") == nil)
        #expect(fixture.list.documentView?.accessibilityChildren()?.count == 400)
        fixture.engine.scroll(to: "r200", animated: false)
        fixture.window.setContentSize(.init(width: 600, height: 800))
        fixture.settle()
        #expect(fixture.topOnScreen("r200") == 0)
    }

    @Test func aNewGlideStartsFromWhereThePageIs() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        fixture.engine.scroll(to: "r100", animated: true, now: 10)
        fixture.engine.glide(now: 10.1)
        let before = fixture.top
        fixture.engine.scroll(to: "r101", animated: true, now: 10.1)
        #expect(abs(fixture.top - before) < 0.5)
    }

    @Test("""
    @spec CHAT-4.7: While the conversation has the keyboard focus, the application shall move through it with Page Up, Page Down, Home, End, Space and Shift-Space.
    """)
    func keysMoveThePage() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        #expect(fixture.list.acceptsFirstResponder)
        let page = fixture.list.contentView.bounds.height
        func moved(_ act: () throws -> Void) rethrows -> CGFloat {
            let id = fixture.middleRow, before = fixture.topOnScreen(id)!
            try act()
            return before - (fixture.engine.topOfRow(id)! - fixture.top)
        }
        #expect(try moved { try fixture.press(.pageUp) } < -page / 2)
        #expect(try moved { try fixture.press(characters: " ", flags: .shift) } < -page / 2)
        #expect(try moved { try fixture.press(.pageDown) } > page / 2)
        try fixture.press(.home)
        #expect(fixture.top == 0)
        try fixture.press(characters: " ")
        #expect(fixture.top > page / 2)
        try fixture.press(.end)
        #expect(fixture.top == fixture.end)
        fixture.rows.append(Fixture.row("new", words: 200))
        fixture.show()
        #expect(fixture.top == fixture.end)
    }

    @Test("""
    @spec CHAT-4.8: While VoiceOver is on, the application shall offer every row of the conversation in order, and bring a row that is not on screen into view when VoiceOver reaches it.
    """)
    func voiceOverReachesEveryRow() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let children = try #require(fixture.list.documentView?.accessibilityChildren())
        #expect(children.count == 400)
        let far = try #require(children[20] as? NSAccessibilityElement)
        #expect(far.accessibilityLabel()?.hasPrefix("Claude. word word") == true)
        far.setAccessibilityFocused(true)
        fixture.settle()
        let top = try #require(fixture.topOnScreen("r20"))
        #expect(top >= 0 && top < 800)
        let after = try #require(fixture.list.documentView?.accessibilityChildren())
        #expect(after.count == 400)
        #expect(after[20] is NSView)
    }

    @Test func aRowThatGrowsByItselfPushesOnlyWhatFollows() async throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let box = Box(), plain = fixture.engine.render
        fixture.engine.render = { $0.id == "r200" ? AnyView(Growing(box: box)) : plain($0) }
        fixture.engine.scroll(to: "r200", animated: false)
        fixture.settle()
        let next = try #require(fixture.topOnScreen("r201"))
        #expect(next == 50)
        box.height = 170
        for _ in 0 ..< 100 where fixture.topOnScreen("r201") != 170 {
            try await Task.sleep(for: .milliseconds(10))
            fixture.settle()
        }
        #expect(fixture.topOnScreen("r200") == 0)
        #expect(fixture.topOnScreen("r201") == 170)
    }

    @Test func aMessageThatOutgrowsOnePartKeepsItsFirstView() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let lives = Lives(), plain = fixture.engine.render
        fixture.engine.render = { part in
            guard part.place.rowID == "new", part.place.index == 0, case .message(let record) = part.row.content,
                  case .message(let message) = record.body else { return plain(part) }
            return AnyView(Living(text: message.text, lives: lives))
        }
        let paragraph = String(repeating: "word ", count: 60)
        func write(_ paragraphs: Int) {
            let text = Array(repeating: paragraph, count: paragraphs).joined(separator: "\n\n")
            fixture.rows.removeAll { $0.id == "new" }
            fixture.rows.append(.init(id: "new", content: .message(.init(id: "new", actor: .agent, body: .message(.init(text: text, isComplete: false))))))
            fixture.show()
        }
        write(1)
        let row = fixture.engine.parts.count - 1
        let first = try #require(fixture.engine.shownView(at: row))
        #expect(lives.started == 1)
        for count in 2 ... 6 { write(count) }
        #expect(fixture.engine.parts.count > row + 1)
        #expect(fixture.engine.shownView(at: row) === first)
        #expect(lives.started == 1)
    }

    @Test("""
    @spec CHAT-4.9: While a question lies over the end of the conversation, the application shall let the last text scroll above it, and shall not move the line being read when the question appears, changes height or goes.
    """)
    func aCoveredEndKeepsTheReadingLine() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let last = "r399"
        func lastBottom() -> CGFloat { fixture.engine.cellFrame(last)!.maxY - fixture.top }
        fixture.engine.setBottomInset(300)
        #expect(lastBottom() == 500)
        fixture.engine.setBottomInset(0)
        #expect(lastBottom() == 800)
        fixture.engine.setBottomInset(300)

        // Near the end, where the page is too short to hold the line once the question goes.
        fixture.read(to: fixture.end - 60)
        let id = fixture.middleRow
        let start = try #require(fixture.topOnScreen(id))
        for inset: CGFloat in [420, 120, 0, 300, 0] {
            fixture.engine.setBottomInset(inset)
            #expect(fixture.topOnScreen(id) == start)
        }
        fixture.rows[399] = Fixture.row(last, words: 170)
        fixture.show()
        #expect(fixture.topOnScreen(id) == start)
        fixture.read(to: fixture.top - 20)
        #expect(fixture.topOnScreen(id) == start + 20)
        // The space left by the question goes as the reader scrolls out of it.
        fixture.read(to: fixture.top - 1_000)
        #expect(fixture.list.documentView!.frame.height == fixture.engine.cellBottomOfLastRow)
    }

    @Test("""
    @spec CHAT-4.10: When the reader comes near the start of the loaded conversation, the application shall ask once for the earlier part, and keep the line being read where it is when it appears.
    """)
    func asksForEarlierRowsNearTheStart() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        var asked = 0
        fixture.engine.loadEarlier = { asked += 1 }
        fixture.show()
        fixture.read(to: 9_000)
        #expect(asked == 0)
        for y in stride(from: 700, through: 100, by: -100) { fixture.read(to: CGFloat(y)) }
        #expect(asked == 1)
        let id = fixture.middleRow
        let start = try #require(fixture.topOnScreen(id))
        fixture.rows = (0 ..< 50).map { Fixture.row("earlier\($0)", words: 90) } + fixture.rows
        fixture.show()
        #expect(fixture.topOnScreen(id) == start)
        #expect(asked == 1)
        try fixture.press(.home)
        #expect(asked == 2)
        // After a load that failed, coming back asks again.
        fixture.read(to: 5_000)
        fixture.read(to: 50)
        #expect(asked == 3)
    }

    @Test func aJumpAsksAgainAfterALoadThatFailedNearTheStart() {
        let fixture = Fixture()
        defer { fixture.close() }
        var asked = 0
        fixture.engine.loadEarlier = { asked += 1 }
        fixture.read(to: 100)
        #expect(asked == 1)
        fixture.engine.earlierRowsFailed()
        fixture.engine.scroll(to: "earlier3", animated: true)
        #expect(asked == 2)
    }

    @Test func aShortConversationAsksForItsEarlierPartByItself() {
        let fixture = Fixture(2)
        defer { fixture.close() }
        var asked = 0
        fixture.engine.loadEarlier = { asked += 1 }
        fixture.show()
        fixture.show()
        #expect(asked == 1)
    }

    @Test func openingARowWhileFollowingKeepsThatRowInPlace() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let id = fixture.middleRow
        let start = try #require(fixture.topOnScreen(id))
        let index = try #require(fixture.rows.firstIndex { $0.id == id })
        fixture.rows[index] = Fixture.row(id, words: 2_000)
        fixture.engine.show(fixture.rows.map { ConversationPart.parts(of: $0, isOpen: false)[0] }, holding: id)
        fixture.settle()
        #expect(fixture.topOnScreen(id) == start)
    }
}
#endif
