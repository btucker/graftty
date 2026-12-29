import XCTest

/// Touches on and around the message rail, on the production session screen.
@MainActor
final class SideRailInteractionTests: XCTestCase {
    private var app: XCUIApplication!
    private var railID = "terminal.scrollbackMap"

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
    }

    private func launchChat() {
        railID = "agent.chat.scrollbackMap"
        app.launchArguments = ["--chat-rail-fixture"]
        app.launch()
        XCTAssertTrue(rail.waitForExistence(timeout: 20))
    }

    private func launchTerminal(arguments: [String] = []) {
        app.launchArguments = ["--side-rail-fixture"] + arguments
        app.launch()
        XCTAssertTrue(rail.waitForExistence(timeout: 20))
        // The session raises the keyboard as it connects, which shortens the rail.
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 20))
    }

    private var rail: XCUIElement { app.descendants(matching: .any)[railID].firstMatch }
    private var cards: XCUIElementQuery { app.buttons.matching(identifier: "scrollbackMap.card") }
    /// The rail reads out the message nearest the top visible row, such as "3 of 8, You · 5m: …".
    /// Its age is left out, since it can change during a test.
    private var place: String { (rail.value as? String ?? "").replacing(#/ · \w+/#, with: "") }
    private var placeIndex: Int { Int(place.prefix { $0.isNumber }) ?? -1 }

    /// A point `inset` in from the right edge and `y` of the way down the rail.
    private func point(inset: CGFloat, y: CGFloat) -> XCUICoordinate {
        let frame = rail.frame
        return app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: app.frame.width - inset, dy: frame.minY + frame.height * y))
    }

    private func swipe(from start: XCUICoordinate, to end: XCUICoordinate) {
        start.press(forDuration: 0, thenDragTo: end, withVelocity: 600, thenHoldForDuration: 0)
    }

    private func expectCards(_ shown: Bool, _ message: String, line: UInt = #line) {
        let settled = expectation(for: NSPredicate { [cards] _, _ in
            MainActor.assumeIsolated { (cards.count > 0) == shown }
        }, evaluatedWith: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [settled], timeout: 5), .completed, message, line: line)
    }

    private func card(_ text: String) -> XCUIElement {
        cards.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    /// Puts the last prompt at the top of the page, so a short scroll back passes it.
    private func goToLastPrompt() {
        openRail(y: 0.85)
        card("Open a draft pull request").tap()
        expectCards(false, "Choosing a card closes the rail")
    }

    private func scrollBack(inset: CGFloat) {
        for _ in 0..<4 { swipe(from: point(inset: inset, y: 0.2), to: point(inset: inset, y: 0.9)) }
    }

    private func expectPlace(_ message: String, line: UInt = #line, _ matches: @escaping (Int) -> Bool) {
        let settled = expectation(for: NSPredicate { [self] _, _ in
            MainActor.assumeIsolated { matches(placeIndex) }
        }, evaluatedWith: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [settled], timeout: 5), .completed, "\(message): \(place)", line: line)
    }

    private func openRail(y: CGFloat = 0.4, line: UInt = #line) {
        point(inset: 8, y: y).tap()
        expectCards(true, "Tapping the rail shows its cards", line: line)
    }

    /// @spec CONTEXT-49.1: While the mobile scrollback map is closed, when the user drags on its strip without holding first, the application shall leave the touch to scrolling and to the edge swipe, and shall keep the map closed.
    func testDraggingAtTheEdgeOnlyScrolls() {
        launchTerminal()
        goToLastPrompt()
        let start = placeIndex
        scrollBack(inset: 15)
        XCTAssertEqual(cards.count, 0, "Scrolling must not open the rail")
        expectPlace("The page scrolls back without jumping") { ((start - 5)..<start).contains($0) }

        goToLastPrompt()
        // Slow enough that the finger has moved only a few points when a hold would begin.
        point(inset: 15, y: 0.3).press(forDuration: 0, thenDragTo: point(inset: 15, y: 0.5), withVelocity: 35, thenHoldForDuration: 0)
        XCTAssertGreaterThanOrEqual(placeIndex, start - 1, "A slow drag scrolls without jumping: \(place)")

        let before = place
        swipe(from: point(inset: 4, y: 0.3), to: point(inset: 200, y: 0.3))
        XCTAssertTrue(app.buttons["Close sidebar"].waitForExistence(timeout: 5), "The edge swipe opens the agents panel")
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 8, dy: app.frame.height / 2)).tap()
        XCTAssertTrue(app.buttons["Close sidebar"].waitForNonExistence(timeout: 5))
        XCTAssertEqual(place, before, "The edge swipe must not move the page")
        XCTAssertEqual(cards.count, 0)
    }

    /// @spec CONTEXT-49.2: When the user taps the mobile scrollback map, including a tap that lasts up to half a second, the application shall show its message cards at that height without moving the page, and shall keep them until the user chooses a card or dismisses them.
    func testTappingOnlyOpensTheCards() {
        launchTerminal()
        let before = place
        point(inset: 8, y: 0.4).press(forDuration: 0.3)
        Thread.sleep(forTimeInterval: 1)
        XCTAssertGreaterThan(cards.count, 0, "A slow tap is still a tap")
        XCTAssertEqual(place, before, "Opening the rail must not move the page")
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 40, dy: rail.frame.midY)).tap()
        expectCards(false, "Tapping off closes the rail")

        openRail()
        XCTAssertEqual(place, before, "Opening the rail must not move the page")
        Thread.sleep(forTimeInterval: 4)
        XCTAssertGreaterThan(cards.count, 0, "The cards stay until dismissed")
        point(inset: 20, y: 0.15).tap()
        expectCards(true, "Tapping elsewhere on the open rail keeps the cards")
        XCTAssertEqual(place, before, "Only a drag or a card moves the page")

        card("retry path").tap()
        expectCards(false, "Choosing a card closes the rail")
        expectPlace("Choosing the first card goes to its message") { $0 <= 2 }
    }

    /// @spec CONTEXT-49.3: When the user holds the closed mobile scrollback map and then drags, or drags along the open map, the application shall scroll the page to follow the finger and close the map on release. If the user holds without dragging, then the application shall not move the page.
    func testHoldingOrDraggingTheOpenRailMovesThePage() {
        launchTerminal()
        let before = place
        point(inset: 8, y: 0.3).press(forDuration: 0.8)
        expectCards(false, "Letting go closes the rail")
        XCTAssertEqual(place, before, "Holding still must not move the page")

        point(inset: 8, y: 0.6).press(forDuration: 0.6, thenDragTo: point(inset: 8, y: 0.1))
        expectCards(false, "Letting go closes the rail")
        expectPlace("Hold and drag follows the finger") { $0 <= 2 }

        openRail()
        swipe(from: point(inset: 20, y: 0.4), to: point(inset: 20, y: 0.9))
        expectCards(false, "Letting go closes the rail")
        expectPlace("Dragging the open rail follows the finger") { $0 >= 6 }
    }

    /// @spec CONTEXT-49.4: While the mobile scrollback map is open, when the user taps outside it and its cards or swipes toward the screen edge from anywhere, including from a card, the application shall close it and do nothing else.
    func testTappingOffOrSwipingAwayOnlyClosesTheRail() {
        launchTerminal()
        let before = place
        let keyboards = app.keyboards.count
        openRail()
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 40, dy: rail.frame.midY)).tap()
        expectCards(false, "Tapping off closes the rail")
        XCTAssertEqual(app.keyboards.count, keyboards, "Tapping off must not toggle the keyboard")

        for (name, inset) in [("the rail", CGFloat(40)), ("a card", 150), ("the page", 300)] {
            openRail()
            // The focused card sits beside the height the rail was tapped at.
            let y = (card("Rename the helper").frame.midY - rail.frame.minY) / rail.frame.height
            swipe(from: point(inset: inset, y: y), to: point(inset: max(2, inset - 120), y: y))
            expectCards(false, "Swiping away from \(name) closes the rail")
            XCTAssertTrue(rail.exists, "Swiping away from \(name) must not leave the session")
            XCTAssertEqual(place, before, "Swiping away from \(name) must not move the page")
        }
    }

    /// @spec CONTEXT-49.5: While the mobile scrollback map is open, when the user scrolls the page beside it, the application shall close the map and scroll the page. When the user drags up or down on a card, the application shall not go to its message.
    func testScrollingThePageClosesTheRail() {
        launchTerminal()
        goToLastPrompt()
        openRail()
        let before = place
        let middle = card("Rename the helper").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        swipe(from: middle, to: middle.withOffset(CGVector(dx: 0, dy: 25)))
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(place, before, "Dragging on a card must not choose it")

        if cards.count == 0 { openRail() }
        let start = placeIndex
        swipe(from: point(inset: 320, y: 0.2), to: point(inset: 320, y: 0.9))
        expectCards(false, "Scrolling closes the rail")
        scrollBack(inset: 320)
        expectPlace("The page scrolls") { $0 < start }
    }

    func testTrackpadScrollingClosesTheRail() throws {
        try XCTSkipUnless(XCUIDevice.shared.supportsPointerInteraction, "Needs an iPad")
        launchTerminal()
        openRail()
        app.scroll(byDeltaX: 0, deltaY: 200)
        expectCards(false, "Scrolling with a trackpad closes the rail")
    }

    /// @spec CONTEXT-49.7: When the user clicks the mobile scrollback map with a mouse or trackpad, or clicks outside the open map, the application shall not send the click to the terminal.
    func testClicksOnTheRailDoNotReachTheTerminal() throws {
        try XCTSkipUnless(XCUIDevice.shared.supportsPointerInteraction, "Needs an iPad")
        launchTerminal(arguments: ["--mouse-program"])
        let reports = app.staticTexts["side-rail.mouse-reports"]
        let page = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 200, dy: rail.frame.midY))
        Thread.sleep(forTimeInterval: 1)
        page.click()
        let reached = expectation(for: NSPredicate(format: "label != '0'"), evaluatedWith: reports)
        XCTAssertEqual(XCTWaiter().wait(for: [reached], timeout: 5), .completed, "The program sees a click on the page")

        let before = reports.label
        point(inset: 8, y: 0.4).click()
        expectCards(true, "Clicking the rail shows its cards")
        page.click()
        expectCards(false, "Clicking off closes the rail")
        openRail()
        point(inset: 20, y: 0.4).click(forDuration: 0.1, thenDragTo: point(inset: 20, y: 0.8))
        page.hover()
        expectCards(false, "Letting go closes the rail")
        Thread.sleep(forTimeInterval: 1)
        XCTAssertEqual(reports.label, before, "The program must not see clicks meant for the rail")

        page.click()
        let clickedAgain = expectation(for: NSPredicate(format: "label != %@", before), evaluatedWith: reports)
        XCTAssertEqual(XCTWaiter().wait(for: [clickedAgain], timeout: 5), .completed, "With the rail closed, clicks reach the program again")
    }

    /// @spec CONTEXT-49.6: While the mobile scrollback map is closed, when the user touches a control that floats over it, the application shall leave the touch to that control.
    func testControlsOverTheRailKeepTheirTouches() {
        launchTerminal()
        // By its symbol: the iPad's own keyboard has a "Hide keyboard" key too.
        let hide = app.buttons["keyboard.chevron.compact.down"]
        for _ in 0..<4 where !hide.isHittable { app.buttons["Escape"].firstMatch.swipeLeft() }
        hide.tap()
        let show = app.buttons["Show keyboard"]
        XCTAssertTrue(show.waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        show.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "The button's far edge lies over the rail")
        XCTAssertEqual(cards.count, 0)
    }

    /// Chat scrolls a SwiftUI list rather than a UIKit terminal, so its gestures compete differently.
    func testChatRailFollowsTheSameRules() {
        launchChat()
        let start = placeIndex
        scrollBack(inset: 15)
        XCTAssertEqual(cards.count, 0, "Scrolling must not open the rail")
        expectPlace("The page scrolls back") { $0 < start }

        let before = place
        openRail()
        XCTAssertEqual(place, before, "Opening the rail must not move the page")
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 40, dy: rail.frame.midY)).tap()
        expectCards(false, "Tapping off closes the rail")
        openRail()
        swipe(from: point(inset: 300, y: 0.4), to: point(inset: 150, y: 0.4))
        expectCards(false, "Swiping away closes the rail")
        XCTAssertEqual(place, before, "Closing the rail must not move the page")

        openRail()
        swipe(from: point(inset: 300, y: 0.7), to: point(inset: 300, y: 0.4))
        expectCards(false, "Scrolling closes the rail")
        point(inset: 8, y: 0.5).press(forDuration: 0.6, thenDragTo: point(inset: 8, y: 0.05))
        expectPlace("Hold and drag follows the finger") { $0 <= 3 }
        expectCards(false, "Letting go closes the rail")
    }
}
