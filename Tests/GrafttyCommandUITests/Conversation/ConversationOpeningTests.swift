import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyCommandUI

@MainActor
struct ConversationOpeningTests {
    private func row(_ id: String, _ actor: ConversationActor = .agent) -> ConversationRow {
        .init(id: id, content: .message(.init(id: id, actor: actor, body: .message(.init(text: id)))))
    }

    private func requests(_ rows: [ConversationRow]...) -> [ConversationRequest] {
        rows.enumerated().map { .init(id: "q\($0)", state: .done, origin: .user, rows: $1) }
    }

    @Test("""
    @spec CHAT-4.32: When a conversation opens, the application shall show the first row the user has not seen under the line New since you left, and its end if everything was seen.
    """)
    func findsWhatIsNew() {
        let all = requests([row("a", .user), row("b")], [row("c", .user), row("d"), row("e")])
        func firstNew(read: Set<String>) -> String? { ConversationOpening.firstNew(in: all, isRead: read.contains) }
        #expect(firstNew(read: ["a"]) == "b")
        #expect(firstNew(read: ["a", "b"]) == "d", "The user wrote c")
        #expect(firstNew(read: ["a", "b", "d", "e"]) == nil)
        #expect(firstNew(read: ["a", "b", "e"]) == "d", "Text can arrive above results that were read")
    }

    @Test("""
    @spec CHAT-4.33: The application shall count a row as read only after it was on screen while the device was in use in the last minute, and the reading position shall move only forward and past no unseen row.
    """)
    func movesTheReadingPosition() {
        let all = requests([row("a", .user), row("b"), row("c")], [row("d", .user), row("e"), row("f")])
        var reading = ConversationReading(), read: Set<String> = ["a"]
        func position(neverRead: Bool = false) -> String? {
            let rows = reading.newlyRead(in: all, neverRead: neverRead, isRead: read.contains)
            read.formUnion(rows)
            return rows.last
        }
        reading.saw(["b"], isUsed: false)
        #expect(position() == nil)
        reading.saw(["b"], isUsed: true)
        #expect(position() == "b")
        reading.saw(["f"], isUsed: true)
        #expect(position() == nil, "c was passed over")
        reading.saw(["c"], isUsed: true)
        #expect(position() == "d", "The user wrote d")
        reading.saw(["e"], isUsed: true)
        #expect(position() == "f")
        #expect(position() == nil)
    }

    @Test func theFirstReadingStartsWhereTheConversationOpened() {
        let all = requests([row("a"), row("b"), row("c")])
        var reading = ConversationReading()
        reading.saw(["b"], isUsed: true)
        #expect(reading.newlyRead(in: all, neverRead: true) { _ in false } == ["b"])
        #expect(reading.newlyRead(in: all, neverRead: false) { _ in false }.isEmpty)
    }

    @Test func theFirstReadingOnlyMovesForward() {
        let all = requests([row("a"), row("b"), row("c"), row("d"), row("e")])
        var reading = ConversationReading(), read: Set<String> = []
        func position(seeing id: String) -> String? {
            reading.saw([id], isUsed: true)
            let rows = reading.newlyRead(in: all, neverRead: true, isRead: read.contains)
            read.formUnion(rows)
            return rows.last
        }
        #expect(position(seeing: "b") == "b")
        #expect(position(seeing: "a") == nil, "The position is already after a")
        #expect(position(seeing: "d") == nil, "c was passed over")
        #expect(position(seeing: "c") == "d")
    }

    // MARK: Key moments

    private final class List: ConversationListControl {
        var readingLine: (rowID: String, offset: CGFloat)?
        var isFollowing = false
        var went: [String] = []
        func scroll(to rowID: String, animated: Bool) { scroll(to: rowID, offset: 0, animated: animated) }
        func scroll(to rowID: String, offset: CGFloat, animated: Bool) { went.append("\(rowID) \(Int(offset))") }
        func scrollToEnd(animated: Bool) { went.append("end") }
        func distanceFromTop(of rowID: String) -> CGFloat? { tops[rowID] }
        var tops: [String: CGFloat] = [:]
    }

    private let moments = ["a", "b", "c"].map { ConversationMoment(id: "\($0)-moment", rowID: $0, at: nil, title: $0) }

    @Test("""
    @spec CHAT-4.34: When someone chooses a key moment, the application shall take the conversation there, and Now shall take it back to where it was.
    """)
    func goesToAMomentAndBack() {
        let list = List(), place = ConversationPlace()
        place.list = list
        list.readingLine = ("x", 30)
        place.go(to: moments[0])
        #expect(place.momentID == "a-moment")
        place.go(to: moments[1])
        place.goToNow()
        #expect(place.momentID == nil)
        #expect(list.went == ["a -80", "b -80", "x 30"])

        list.isFollowing = true
        place.go(to: moments[1])
        list.isFollowing = false
        place.goToNow()
        #expect(list.went.last == "end")
    }

    @Test("""
    @spec CHAT-4.45: While the conversation shows a key moment that someone chose, the application shall tell that moment apart from one that scrolling reached, until they go to Now, to another row or scroll by hand.
    """)
    func knowsWhichMomentWasChosen() {
        let list = List(), place = ConversationPlace()
        place.list = list
        list.tops = ["a": 80, "b": 700, "c": 1_400]

        place.placeChanged(in: moments)
        #expect(place.momentID == "a-moment")
        #expect(place.chosenMomentID == nil, "Scrolling got there")

        func choose() {
            place.go(to: moments[0])
            place.placeChanged(in: moments)
            #expect(place.chosenMomentID == "a-moment", "The page arrived")
        }
        choose()
        place.placeChanged(in: moments)
        #expect(place.momentID == "a-moment")
        #expect(place.chosenMomentID == nil, "A scroll by hand near the moment")

        choose()
        place.goToNow()
        #expect(place.chosenMomentID == nil)
        place.placeChanged(in: moments)

        choose()
        place.show(rowID: "x")
        #expect(place.chosenMomentID == nil)
        place.placeChanged(in: moments)

        place.step(1, in: moments)
        #expect(place.chosenMomentID == "b-moment")
        place.wentElsewhere()
        #expect(place.chosenMomentID == nil)
    }

    @Test func stepsThroughMomentsAndStopsAtTheEnds() {
        let list = List(), place = ConversationPlace()
        place.list = list
        list.isFollowing = true
        place.step(1, in: moments)
        #expect(list.went.isEmpty)
        place.step(-1, in: moments)
        #expect(place.momentID == "c-moment")
        place.step(-1, in: moments); place.step(-1, in: moments); place.step(-1, in: moments)
        #expect(place.momentID == "a-moment")
        place.step(1, in: moments); place.step(1, in: moments); place.step(1, in: moments)
        #expect(place.momentID == nil)
    }

    @Test func scrollingByHandMovesTheMoment() {
        let list = List(), place = ConversationPlace()
        place.list = list
        list.tops = ["a": -900, "b": 40, "c": 700]
        place.placeChanged(in: moments)
        #expect(place.momentID == "b-moment")
        list.isFollowing = true
        place.placeChanged(in: moments)
        #expect(place.momentID == nil)
    }

    @Test func arrivingKeepsTheChosenMomentAndMarksIt() {
        let list = List(), place = ConversationPlace()
        place.list = list
        list.tops = ["a": 80, "b": 80]
        place.go(to: moments[0])
        #expect(place.markedRowID == nil)
        place.arrived()
        #expect(place.markedRowID == "a")
        #expect(place.momentID == "a-moment")
    }

    @Test("""
    @spec CHAT-4.35: If a conversation has fewer than two key moments, then the application shall not show the row of them.
    """)
    func oneMomentNeedsNoRow() {
        #expect(!MomentsRow.isShown(Array(moments.prefix(1))))
        #expect(MomentsRow.isShown(Array(moments.prefix(2))))
    }
}
