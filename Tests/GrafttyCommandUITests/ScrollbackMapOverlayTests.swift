#if os(macOS)
import AppKit
import GrafttyProtocol
import SwiftUI
import Testing
@testable import GrafttyCommandUI

@MainActor
private final class FakeScrollback: TerminalScrollback {
    var rows: [String]
    var ready = true
    var reads = 0
    var readRanges: [Range<Int>] = []
    var scrolled: [Int] = []
    var coveredTopRows = 0
    var firstRowReads = 0
    var oldestRowOnRead: ((Int) -> String)?
    var stateProvider: (() -> ScrollbackState?)?
    init(rows: [String]) { self.rows = rows }
    func scrollbackState() -> ScrollbackState? { stateProvider?() }
    func firstRowText() -> String? {
        firstRowReads += 1
        if let oldestRowOnRead { return oldestRowOnRead(firstRowReads) }
        return ready ? rows.first : nil
    }
    func scrollbackRows(limit: Int) -> ScrollbackRows? {
        scrollbackRows(fromRow: 0, limit: limit)
    }
    func captureScrollback(fromRow: Int, limit: Int) -> ScrollbackRowDecoder {
        let snapshot = scrollbackRows(fromRow: fromRow, limit: limit)
        return { snapshot }
    }
    private func scrollbackRows(fromRow: Int, limit: Int) -> ScrollbackRows? {
        reads += 1
        guard ready else { return nil }
        let total = rows.count
        let windowFirst = max(0, total - max(0, limit))
        let first = min(total, max(windowFirst, fromRow))
        readRanges.append(first..<total)
        return ScrollbackRows(rows: Array(rows[first..<total]), firstRow: first, totalRows: total)
    }
    func scroll(toRow row: Int) { scrolled.append(row) }
}

private let start = Date(timeIntervalSince1970: 1_792_411_200)

/// A human input, then a peer message, then a second human input.
private func sampleTimeline() -> WorktreeTimeline {
    var history = WorktreeHistory()
    history.record(.init(text: "open a pr for the sidebar fix", at: start))
    history.record(.init(text: "<graftty-peer-message agent=\"/repo/layout#claude\">The layout agent finished checking every split view and found no regressions in the sidebar.</graftty-peer-message>",
                         at: start.addingTimeInterval(600)))
    history.record(.init(text: "keep going, this is not security related", at: start.addingTimeInterval(1200)))
    return WorktreeTimeline(history: history, brief: nil)
}

private func sampleRows() -> [String] {
    var rows = Array(repeating: "⏺ working…", count: 600)
    rows[40] = "> open a pr for the sidebar fix"
    rows[300] = "The layout agent finished checking every split view and found no regressions in the sidebar."
    rows[560] = "> keep going, this is not security related"
    return rows
}

@MainActor private func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
}

/// Shows `view` offscreen long enough for preview cards, hidden until measured, to settle.
@MainActor private func settledWindow(showing view: some View, size: CGSize) async throws -> NSWindow {
    _ = NSApplication.shared
    let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10000, y: -10000), size: size),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: view)
    window.orderFront(nil)
    try await Task.sleep(for: .milliseconds(400))
    window.contentView?.layoutSubtreeIfNeeded()
    return window
}

private final class FocusedRowProbe: @unchecked Sendable {
    var anchorsFocusedRow: Bool?
    func record(_ anchors: Bool) { anchorsFocusedRow = anchors }
}

private func render(_ view: some View, size: CGSize, named name: String) throws {
    guard let path = ProcessInfo.processInfo.environment["GRAFTTY_HISTORY_RENDER_DIR"] else { return }
    let directory = URL(fileURLWithPath: path, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
        .background(Color(red: 0.11, green: 0.12, blue: 0.15)).environment(\.colorScheme, .dark))
    let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10000, y: -10000), size: size),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: .darkAqua)
    window.contentView = host
    window.orderFront(nil)
    defer { window.close() }
    host.layoutSubtreeIfNeeded()
    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: bitmap)
    try bitmap.representation(using: .png, properties: [:])?.write(to: directory.appendingPathComponent(name + ".png"))
}

@MainActor
@Suite("@spec CONTEXT-34: While an agent pane contains located messages, the application shall show a map of the entire scrollback with marks for human inputs, peer messages, and agent responses, merge marks closer than three points or whose bars overlap, and outline the visible rows. If no message is located, then the application shall hide the map.")
struct ScrollbackMapPresenceTests {
    @Test func rowsMapProportionallyOntoTheStrip() {
        let layout = ScrollbackMapLayout(height: 100, totalRows: 1000)
        #expect(layout.y(forRow: 0) == 0)
        #expect(layout.y(forRow: 500) == 50)
        #expect(layout.y(forRow: 1000) == 100)
        #expect(layout.row(forY: 50) == 500)
        #expect(layout.row(forY: -5) == 0)
        #expect(layout.row(forY: 500) == 999)
    }

    @Test func nearbyMarksMergeAndHumanInputWinsTheColor() {
        let layout = ScrollbackMapLayout(height: 100, totalRows: 1000)
        let marks = [
            ScrollbackMap.Mark(row: 100, kind: .peer, eventID: "a"),
            ScrollbackMap.Mark(row: 120, kind: .input, eventID: "b"),  // 2 pt below a
            ScrollbackMap.Mark(row: 400, kind: .peer, eventID: "c"),
            ScrollbackMap.Mark(row: 430, kind: .peer, eventID: "d"),   // 3 pt below c
        ]
        let clusters = layout.clusters(marks)
        #expect(clusters.map { $0.marks.map(\.eventID) } == [["a", "b"], ["c"], ["d"]])
        #expect(clusters.map(\.kind) == [.input, .peer, .peer])
        let edge = layout.clusters([ScrollbackMap.Mark(row: 1000, kind: .input, eventID: "e")])
        #expect(edge[0].y == 100 - ScrollbackMapLayout.markHeight, "A mark on the last row stays inside the strip")
    }

    @Test func aChainOfCloseMarksNeverMergesMarksThreePointsApart() {
        let layout = ScrollbackMapLayout(height: 100, totalRows: 1000)
        // Each mark is 2 pt below the previous one, so neighbors are close but a and c are 4 pt apart.
        let marks = ["a", "b", "c", "d"].enumerated().map { index, id in
            ScrollbackMap.Mark(row: 100 + index * 20, kind: .peer, eventID: id)
        }
        #expect(layout.clusters(marks).map { $0.marks.map(\.eventID) } == [["a", "b"], ["c", "d"]])
    }

    @Test func viewportBoxCoversTheVisibleRows() {
        let layout = ScrollbackMapLayout(height: 100, totalRows: 1000)
        let box = layout.viewportBox(ScrollbackViewport(offset: 800, length: 100, total: 1000))
        #expect(box.y == 80 && box.height == 10)
        let tiny = layout.viewportBox(ScrollbackViewport(offset: 1000, length: 5, total: 1000))
        #expect(tiny.height == ScrollbackMapLayout.minimumViewportHeight)
        #expect(tiny.y + tiny.height <= 100, "The box stays inside the strip")
        let grown = ScrollbackMapLayout(height: 100, map: ScrollbackMap(totalRows: 500, marks: []),
                                        viewport: ScrollbackViewport(offset: 0, length: 50, total: 1000))
        #expect(grown.totalRows == 1000, "Rows added since the last scan still fit on the strip")
    }

    @Test func macRailFillsTheAvailableHeightAndHidesWithoutMarks() throws {
        let timeline = sampleTimeline()
        let map = ScrollbackMap.locate(ScrollbackMap.messages(in: timeline), rows: sampleRows())
        #expect(map.marks.map(\.kind) == [.input, .peer, .input])
        let entries = ScrollbackMapEntry.entries(in: timeline)
        let viewport = ScrollbackViewport(offset: 520, length: 60, total: 600)
        let shown = NSHostingView(rootView: ScrollbackMapOverlay(map: map, viewport: viewport, entries: entries,
                                                                 availableHeight: 264, scroll: { _ in }))
        #expect(shown.fittingSize.width == 14)
        #expect(shown.fittingSize.height == 264)
        let empty = NSHostingView(rootView: ScrollbackMapOverlay(map: ScrollbackMap(totalRows: 600, marks: []), viewport: viewport,
                                                                 entries: entries, scroll: { _ in }))
        #expect(empty.fittingSize == .zero)
        try render(ScrollbackMapOverlay(map: map, viewport: viewport, entries: entries, availableHeight: 180, scroll: { _ in })
            .padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing),
            size: CGSize(width: 320, height: 200), named: "scrollback-map-idle")
    }
}

@MainActor
@Suite("@spec CONTEXT-35: When the user hovers over, touches, or drags along the scrollback map, the application shall preview the nearest visible mark using a message of the kind shown by that mark, with human input verbatim and a sparkle next to a generated peer gist. While the user drags, the application shall center the row under the pointer or finger. When the user clicks a mark on Mac, the application shall scroll its row to the top of the terminal.")
struct ScrollbackMapScrubTests {
    @Test("@spec CONTEXT-57.3: When the pointer enters the Mac scrollback gutter or the strip its expanded marks cover, the application shall use window pointer tracking to reveal previews at the pointer’s height. While the pointer moves from the rail into its previews, the application shall keep the previews fixed until the pointer leaves the rail and preview area and shall pass input outside the gutter and message boxes through to the terminal.", arguments: [1.0, 7.0, 13.0])
    func nativeTerminalAndGutterEachReceiveTheirOwnInput(x: Double) async throws {
        _ = NSApplication.shared
        let terminal = MapTerminalFixture()
        let timeline = sampleTimeline()
        let map = ScrollbackMap.locate(ScrollbackMap.messages(in: timeline), rows: sampleRows())
        let viewport = ScrollbackViewport(offset: 520, length: 60, total: 600)
        let scrollback = FakeScrollback(rows: sampleRows())
        let model = ScrollbackMapModel(terminal: scrollback, debounce: .zero)
        model.update(viewport: viewport)
        let content = MapTerminalRepresentable(view: terminal)
            .macScrollbackMapGutter(timeline: timeline, model: model, background: .black, topInset: 24)
            .onTapGesture { }
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 400, height: 300),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        await waitUntil { model.map != nil }
        host.layoutSubtreeIfNeeded()
        let terminalPoint = terminal.convert(NSPoint(x: 20, y: 200), to: host.superview)
        #expect(host.hitTest(terminalPoint) === terminal, "The map host must leave the rest of the terminal available for input")
        func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
        let pointer = try #require(descendants(host).compactMap { $0 as? ScrollbackMapPointerView }.first)
        let railFrame = pointer.convert(pointer.bounds, to: host)
        let terminalFrame = terminal.convert(terminal.bounds, to: host)
        #expect(railFrame.minX == terminalFrame.maxX)
        #expect(pointer.bounds.height == 264)
        #expect(pointer.previewArea == nil, "The fixture begins with the rail idle")
        let idleTracking = try #require(host.trackingAreas.first { $0.owner === pointer },
            "The window must pick up pointer motion before the first preview is displayed")
        #expect(idleTracking.options.contains(.mouseMoved))
        let layout = ScrollbackMapLayout(height: 252, map: map, viewport: viewport)
        let markY = layout.y(forRow: 40)
        let point = pointer.convert(NSPoint(x: x, y: ScrollbackMapLayout.stripInset.top + markY), to: nil)
        let hit = host.hitTest(host.superview?.convert(point, from: nil) ?? point)
        #expect(hit === pointer, "The map owns hit testing in the gutter")
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            window.sendEvent(event)
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(scrollback.scrolled == [40], "The full gutter width receives clicks")
        #expect(terminal.clicks == 0, "Map clicks must not reach the terminal")

        pointer.scrollWheel(with: MapWheelEvent(point: point))
        #expect(terminal.wheels == 0, "The wheel over the map steps messages; the terminal stays put (CONTEXT-57.18)")
        let steppedFrom = try #require(map.marks.firstIndex { $0.row == 40 })
        pointer.onClick?(ScrollbackMapLayout.stripInset.top + markY)
        #expect(scrollback.scrolled.last == map.marks[steppedFrom + 1].row, "A click after the wheel goes to the message the wheel focused")

        let moved = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
        pointer.mouseMoved(with: moved)
        host.layoutSubtreeIfNeeded()
        #expect(pointer.convert(pointer.bounds, to: host) == railFrame)
        #expect(terminal.convert(terminal.bounds, to: host) == terminalFrame)
        let previewPoint = terminal.convert(NSPoint(x: 20, y: 36), to: host.superview)
        #expect(host.hitTest(previewPoint) === terminal, "Terminal space outside the cards still receives input")
        pointer.onClick?(ScrollbackMapLayout.stripInset.top + layout.y(forRow: 300))
        #expect(scrollback.scrolled.last == 300)
        await waitUntil { pointer.previewArea != nil }
        let area = try #require(pointer.previewArea)
        #expect(area.minX < 0 && area.maxX == railFrame.width)
        #expect(host.trackingAreas.contains { $0 === idleTracking }, "Showing previews keeps the original tracking area")
        func moveEvent(x: CGFloat) throws -> NSEvent {
            let location = pointer.convert(NSPoint(x: x, y: area.midY), to: nil)
            return try #require(NSEvent.mouseEvent(with: .mouseMoved, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
        }
        let overCard = try moveEvent(x: area.minX + 1)
        pointer.mouseMoved(with: overCard)
        await Task.yield()
        host.layoutSubtreeIfNeeded()
        #expect(pointer.previewArea == area, "Moving off the rail toward the cards keeps the layout fixed")
        pointer.mouseMoved(with: try moveEvent(x: area.minX - 1))
        await waitUntil { pointer.previewArea == nil }
        #expect(pointer.previewArea == nil)
        #expect(host.trackingAreas.contains { $0 === idleTracking }, "The idle rail remains ready to open again")
        #expect(pointer.convert(pointer.bounds, to: host) == railFrame)

        let dragY: CGFloat = 217
        for (type, y) in [(NSEvent.EventType.leftMouseDown, markY), (.leftMouseDragged, dragY), (.leftMouseUp, dragY)] {
            let y = ScrollbackMapLayout.stripInset.top + y
            let location = pointer.convert(NSPoint(x: x, y: y), to: nil)
            let event = try #require(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
            window.sendEvent(event)
        }
        let scrolled = try #require(scrollback.scrolled.last)
        #expect(abs(scrolled - layout.scrubTopRow(atY: dragY, viewportLength: viewport.length)) <= 1,
                "Native event coordinates may round to the nearest pixel")
        #expect(terminal.clicks == 0)
    }

    @Test(arguments: [LayoutDirection.leftToRight, .rightToLeft])
    func hoverReachesTheTipOfTheExpandedMarkWhileIdle(direction: LayoutDirection) async throws {
        let terminal = MapTerminalFixture()
        let timeline = sampleTimeline()
        let scrollback = FakeScrollback(rows: sampleRows())
        let model = ScrollbackMapModel(terminal: scrollback, debounce: .zero)
        let window = try await settledWindow(showing: MapTerminalRepresentable(view: terminal)
            .macScrollbackMapGutter(timeline: timeline, model: model, background: .black, topInset: 0)
            .environment(\.layoutDirection, direction), size: CGSize(width: 400, height: 300))
        defer { window.close() }
        let host = try #require(window.contentView)
        func trackedRail() -> ScrollbackMapPointerView? {
            host.layoutSubtreeIfNeeded()
            return host.trackingAreas.compactMap { $0.owner as? ScrollbackMapPointerView }.first
        }
        await waitUntil { trackedRail() != nil }
        let pointer = try #require(trackedRail())
        let y = pointer.bounds.midY
        func motion(pointsIntoTerminal distance: CGFloat) throws -> NSEvent {
            let x = direction == .leftToRight ? pointer.bounds.minX - distance : pointer.bounds.maxX + distance
            let location = pointer.convert(NSPoint(x: x, y: y), to: nil)
            return try #require(NSEvent.mouseEvent(with: .mouseMoved, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
        }

        // The widest mark reaches 14.5 points into the terminal.
        var hoverY: CGFloat?
        let onHover = pointer.onHover
        pointer.onHover = { hoverY = $0; onHover?($0) }
        pointer.mouseMoved(with: try motion(pointsIntoTerminal: 15))
        #expect(hoverY == nil)
        let tip = try motion(pointsIntoTerminal: 14)
        pointer.mouseMoved(with: tip)
        #expect(hoverY == y)
        await waitUntil { pointer.previewArea != nil }
        #expect(pointer.previewArea != nil)
        let hitPoint = try #require(host.superview).convert(tip.locationInWindow, from: nil)
        #expect(host.hitTest(hitPoint) === terminal)
        #expect(scrollback.scrolled.isEmpty)
    }

    @Test func clickingGroupedBoxAfterWheelScrubJumpsToFocusedMessage() async throws {
        _ = NSApplication.shared
        let terminal = MapTerminalFixture()
        var history = WorktreeHistory()
        var rows = Array(repeating: "", count: 400)
        for index in 0..<5 {
            let prompt = "This is distinct message number \(index) in the group"
            rows[100 + index * 4] = "> " + prompt
            history.record(.init(text: prompt, at: start.addingTimeInterval(Double(index))))
        }
        let transcript = FakeScrollback(rows: rows)
        let model = ScrollbackMapModel(terminal: transcript, debounce: .zero)
        let host = NSHostingView(rootView: MapTerminalRepresentable(view: terminal)
            .macScrollbackMapGutter(timeline: .init(history: history, brief: nil), model: model,
                                    background: .black, topInset: 0))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 440, height: 412),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        await waitUntil { model.map?.marks.count == 5 }
        let map = try #require(model.map)
        #expect(map.marks.map(\.row) == [100, 104, 108, 112, 116])
        host.layoutSubtreeIfNeeded()
        let pointer = try #require(host.hitTest(NSPoint(x: host.bounds.maxX - 6, y: host.bounds.midY)) as? ScrollbackMapPointerView)
        func event(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: pointer.convert(point, to: nil), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
        }
        let inset = ScrollbackMapLayout.stripInset
        let layout = ScrollbackMapLayout(height: pointer.bounds.height - inset.top - inset.bottom, map: map, viewport: model.viewport)
        let railPoint = CGPoint(x: 7, y: inset.top + layout.y(forRow: 112))
        pointer.mouseMoved(with: try event(.mouseMoved, at: railPoint))
        let destination = try #require(map.marks.last)
        await waitUntil { pointer.previewRows[destination.eventID] != nil }
        let initialRow = try #require(pointer.previewRows[destination.eventID])
        let cardPoint = CGPoint(x: initialRow.midX, y: initialRow.midY)
        let cardHit = try #require(host.hitTest(pointer.convert(cardPoint, to: host.superview)) as? ScrollbackPreviewButtonInput.InputView)
        cardHit.scrollWheel(with: MapWheelEvent(point: pointer.convert(cardPoint, to: nil)))
        #expect(terminal.wheels == 0, "The wheel over a preview steps messages; the terminal stays put (CONTEXT-57.18)")
        // Click after SwiftUI has applied the newly focused row to the native card.
        await waitUntil { (pointer.previewRows[destination.eventID]?.height ?? 0) > initialRow.height }
        let focusedRow = try #require(pointer.previewRows[destination.eventID])
        #expect(focusedRow.height > initialRow.height)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try event(type, at: CGPoint(x: focusedRow.midX, y: focusedRow.midY)))
        }
        await waitUntil { !transcript.scrolled.isEmpty }
        #expect(transcript.scrolled == [116])
        #expect(terminal.clicks == 0)
    }

    @Test func scrubbingCentersTheRowUnderThePointer() {
        let layout = ScrollbackMapLayout(height: 100, totalRows: 1000)
        #expect(layout.scrubTopRow(atY: 50, viewportLength: 40) == 480)
        #expect(layout.scrubTopRow(atY: 1, viewportLength: 40) == 0, "Scrubbing never scrolls above the first row")
    }

    @Test func clicksLandOnMarksWithinTolerance() {
        let layout = ScrollbackMapLayout(height: 100, totalRows: 1000)
        let map = ScrollbackMap(totalRows: 1000, marks: [
            .init(row: 200, kind: .input, eventID: "a"), .init(row: 700, kind: .peer, eventID: "b"),
        ])
        #expect(layout.tapTarget(in: map, atY: 24)?.eventID == "a")
        #expect(layout.tapTarget(in: map, atY: 45) == nil, "A click between marks scrubs instead")
        #expect(layout.nearestMark(in: map, toY: 44)?.eventID == "a")
        #expect(layout.nearestMark(in: map, toY: 46)?.eventID == "b")
    }

    @Test func aMixedOrangeMarkPreviewsAndJumpsToTheInput() {
        let layout = ScrollbackMapLayout(height: 100, totalRows: 100)
        let input = ScrollbackMap.Mark(row: 40, kind: .input, eventID: "input")
        let reply = ScrollbackMap.Mark(row: 41, kind: .peer, eventID: "reply")
        let map = ScrollbackMap(totalRows: 100, marks: [input, reply])
        #expect(layout.previewTarget(in: map, atY: 41) == input)
        #expect(layout.tapTarget(in: map, atY: 41) == input)
    }

    @Test func aMixedPurpleMarkPreviewsTheIncomingMessage() {
        let layout = ScrollbackMapLayout(height: 100, totalRows: 100)
        let incoming = ScrollbackMap.Mark(row: 40, kind: .peer, eventID: "incoming")
        let response = ScrollbackMap.Mark(row: 41, kind: .peer, eventID: "response")
        let map = ScrollbackMap(totalRows: 100, marks: [incoming, response])
        #expect(layout.previewTarget(in: map, atY: 41, isIncoming: { $0 == incoming.eventID }) == incoming)
    }

    @Test func labelNamesTheSpeakerAndKeepsHumanInputVerbatim() throws {
        let timeline = sampleTimeline()
        let entries = ScrollbackMapEntry.entries(in: timeline)
        let input = try #require(entries[timeline.events[0].id])
        let peer = try #require(entries[timeline.events[1].id])
        #expect(input.kind == .input && input.text == "open a pr for the sidebar fix")
        #expect(input.heading().hasPrefix("You · "))
        #expect(peer.kind == .peer && peer.heading().hasPrefix("layout · "))
    }

    @Test func aGistThatFinishesAfterFocusMovesIsDropped() async {
        // Long enough that the provider must summarize instead of showing it verbatim.
        let text = String(repeating: "The layout agent checked another split view. ", count: 3)
        let entry = ScrollbackMapEntry(kind: .peer, text: text, timestamp: nil, sender: "layout")
        let gists = PeerMessageGistProvider { _ in
            try await Task.sleep(for: .milliseconds(100))
            return "Summary of the mark the pointer already left"
        }
        let load = Task { await ScrollbackMapOverlay.gist(for: entry, from: gists) }
        load.cancel()
        #expect(await load.value == nil, "A hover that moved on must not label the new mark with this gist")
        #expect(await ScrollbackMapOverlay.gist(for: entry, from: gists)?.isGenerated == true)
    }

    @Test func scrubbingScrollsTheModelsTerminal() async throws {
        let terminal = FakeScrollback(rows: sampleRows())
        let model = ScrollbackMapModel(terminal: terminal, debounce: .zero)
        model.scroll(toRow: 300)
        #expect(terminal.scrolled == [300])
    }

    @Test func aChosenMessageLandsBelowTheRowsBehindTheHeader() async throws {
        let messages = ScrollbackMap.messages(in: sampleTimeline())
        let map = ScrollbackMap.locate(messages, rows: sampleRows())
        var scrolled: [Int] = []
        let overlay = ScrollbackMapOverlay(map: map, viewport: ScrollbackViewport(offset: 270, length: 60, total: 600, coveredRows: 4),
                                           entries: [:], scroll: { scrolled.append($0) })
        overlay.reveal(40)
        overlay.reveal(2)
        #expect(scrolled == [36, 0])

        let terminal = FakeScrollback(rows: sampleRows())
        terminal.coveredTopRows = 4
        let mark = try #require(map.marks.last)
        #expect(await terminal.reveal(eventID: mark.eventID, messages: messages))
        #expect(terminal.scrolled == [mark.row - 4])
    }

    @Test func rendersTheLiveLabel() throws {
        let timeline = sampleTimeline()
        let map = ScrollbackMap.locate(ScrollbackMap.messages(in: timeline), rows: sampleRows())
        let entries = ScrollbackMapEntry.entries(in: timeline)
        let viewport = ScrollbackViewport(offset: 270, length: 60, total: 600)
        let cardHeight: CGFloat = 210
        let layout = ScrollbackMapLayout(height: cardHeight - 12, map: map, viewport: viewport)
        let gists = PeerMessageGistProvider { _ in "Layout agent found no sidebar regressions" }
        for (name, row) in [("scrollback-map-scrub-input", 40), ("scrollback-map-scrub-peer", 300)] {
            try render(ScrollbackMapOverlay(map: map, viewport: viewport, entries: entries, gists: gists,
                                            availableHeight: cardHeight, availableWidth: 300,
                                            focusY: layout.y(forRow: row), scroll: { _ in })
                .padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing),
                size: CGSize(width: 320, height: 240), named: name)
        }
    }
}

@MainActor
private final class MapWheelEvent: NSEvent {
    let point: NSPoint
    init(point: NSPoint) { self.point = point; super.init() }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var locationInWindow: NSPoint { point }
    override var type: NSEvent.EventType { .scrollWheel }
    override var scrollingDeltaY: CGFloat { -1 }
    override var hasPreciseScrollingDeltas: Bool { false }
    override var momentumPhase: NSEvent.Phase { [] }
}

private final class MapTerminalFixture: NSView {
    var clicks = 0
    var wheels = 0
    override var isFlipped: Bool { true }
    override func mouseDown(with event: NSEvent) { clicks += 1 }
    override func scrollWheel(with event: NSEvent) { wheels += 1 }
}

private struct MapTerminalRepresentable: NSViewRepresentable {
    let view: MapTerminalFixture
    func makeNSView(context: Context) -> MapTerminalFixture { view }
    func updateNSView(_ nsView: MapTerminalFixture, context: Context) { }
}

@Suite("@spec CONTEXT-57.1: While the user hovers over, browses, holds, or scrubs the scrollback map, the application shall group close user messages in shared cards beside their marks and connect each group to its span with a gradient. If all cards cannot fit, then the application shall prioritize the focused message and nearby cards.")
struct ScrollbackMapPreviewTests {
    @MainActor
    @Test("@spec CONTEXT-57.7: When the user clicks or taps a scrollback message box, the application shall scroll to the message focused inside the box, else the first message associated with the box, including when its excerpt is hidden.",
          arguments: [true, false])
    func clickingGroupUsesFocusedMessageWhenItBelongsToTheGroup(focused: Bool) async throws {
        let group = ScrollbackMapPreviewGroup(messages: ["first", "second"].enumerated().map { index, id in
            ScrollbackMapPreview(id: id, entry: .init(kind: .input, text: id, timestamp: nil, sender: nil),
                y: 65 + CGFloat(index) * 8)
        })
        var selected: [String] = []
        let window = try await settledWindow(showing: ScrollbackMapPreviews(
            groups: [group], height: 150, cardWidth: 180, gap: 48, railCenter: 18, focusY: 73,
            maximumShift: 24, focusedID: focused ? "second" : nil, responseGist: nil,
            onSelect: { selected.append($0) }), size: CGSize(width: 228, height: 150))
        defer { window.close() }
        let host = try #require(window.contentView)
        let location = host.convert(NSPoint(x: 90, y: 73), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
        }
        await waitUntil { !selected.isEmpty }
        #expect(selected == [focused ? "second" : "first"])
    }

    @Test func previewsAllLocatedInputsAndOnlyTheFocusedAgentMessage() {
        let layout = ScrollbackMapLayout(height: 150, totalRows: 150)
        let first = ScrollbackMap.Mark(row: 20, kind: .input, eventID: "first")
        let merged = ScrollbackMap.Mark(row: 21, kind: .input, eventID: "merged")
        let peer = ScrollbackMap.Mark(row: 22, kind: .peer, eventID: "peer")
        let focused = ScrollbackMap.Mark(row: 55, kind: .peer, eventID: "focused")
        let last = ScrollbackMap.Mark(row: 110, kind: .input, eventID: "last")
        let map = ScrollbackMap(totalRows: 150, marks: [first, merged, peer, focused, last])
        let previews = layout.previewAnchors(in: map, focused: focused)
        #expect(previews.map(\.mark) == [first, merged, focused, last])
        #expect(zip(previews.map(\.y), [21, 21, 55, 110]).allSatisfy { abs($0 - $1) < 0.01 })
    }

    @Test func groupsNearbyInputsWithoutMergingTheFocusedAgentCard() {
        let previews = [30.0, 36, 52, 76, 100, 192].enumerated().map { index, y in
            ScrollbackMapPreview(id: String(index),
                entry: ScrollbackMapEntry(kind: index == 1 ? .peer : .input, text: "Message",
                                          timestamp: nil, sender: nil),
                y: y)
        }
        let groups = ScrollbackMapPreviewGroup.group(previews, maximumGap: 28, maximumSpan: 64)
        #expect(groups.map { $0.messages.map(\.id) } == [["1"], ["0", "2", "3"], ["4"], ["5"]])
        #expect(groups[1].startY == 30 && groups[1].endY == 76 && groups[1].y == 53)
    }

    @Test("@spec CONTEXT-57.17: While a preview card lists several messages on Mac, when the pointer moves over one of them, the application shall focus that message as the rail does, enlarging it and marking it on the rail, without changing which messages the card lists, and activating the card shall go to that message.")
    func hoveringARowFocusesItWithoutMovingTheWindow() throws {
        let messages = (0..<10).map { index in
            ScrollbackMapPreview(id: String(index),
                entry: ScrollbackMapEntry(kind: .input, text: "Message", timestamp: nil, sender: nil),
                y: Double(index) * 4)
        }
        let group = try #require(ScrollbackMapPreviewGroup.group(messages, maximumGap: 28, maximumSpan: 96).first)
        let hovered = group.fisheye(focusedID: "0", windowID: "5")
        #expect(hovered.rows.map(\.preview.id) == ["2", "3", "4", "5", "6", "7", "8"])
        let inWindow = group.fisheye(focusedID: "8", windowID: "5")
        #expect(inWindow.rows.map(\.preview.id) == ["2", "3", "4", "5", "6", "7", "8"])
        #expect(inWindow.rows.map(\.distance) == [6, 5, 4, 3, 2, 1, 0])
        #if os(macOS)
        let rows = ["a": CGRect(x: -200, y: 10, width: 180, height: 14), "b": CGRect(x: -200, y: 28, width: 180, height: 14)]
        #expect(ScrollbackPreviewRows.row(at: CGPoint(x: -100, y: 34), in: rows) == "b")
        #expect(ScrollbackPreviewRows.row(at: CGPoint(x: -100, y: 80), in: rows) == nil)
        #endif
    }

    @Test("@spec CONTEXT-57.18: While the pointer is over a scrollback rail or its preview cards on Mac, when the user turns the scroll wheel, the application shall move the focused message to the next or previous message, one per wheel notch or per 16 points of trackpad travel, stopping at the first and last message, and shall leave the terminal where it is.")
    func theWheelStepsTheFocusedMessage() {
        var wheel = ScrollbackWheelSteps()
        #expect(wheel.steps(delta: -1, precise: false) == 1)
        #expect(wheel.steps(delta: 3, precise: false) == -1)
        #expect(wheel.steps(delta: -10, precise: true) == 0)
        #expect(wheel.steps(delta: -10, precise: true) == 1)
        #expect(wheel.steps(delta: 40, precise: true) == -2)
        let ids = ["a", "b", "c"]
        #expect(ScrollbackWheelSteps.focus(after: "a", steps: 1, in: ids) == "b")
        #expect(ScrollbackWheelSteps.focus(after: "b", steps: 5, in: ids) == "c")
        #expect(ScrollbackWheelSteps.focus(after: "b", steps: -5, in: ids) == "a")
        #expect(ScrollbackWheelSteps.focus(after: nil, steps: 1, in: ids) == nil)
    }

    @Test("@spec CONTEXT-57.12: While the user hovers over, browses, or scrubs the scrollback map over a group of close messages, the application shall list up to seven of the group's messages in rail order around the focused one, enlarge the focused message, shrink the others with their distance from it, and connect the focused message to its own mark.")
    func fisheyeListsTheGroupAroundTheFocusedMessage() throws {
        let messages = (0..<10).map { index in
            ScrollbackMapPreview(id: String(index),
                entry: ScrollbackMapEntry(kind: .input, text: "Message", timestamp: nil, sender: nil),
                y: Double(index) * 4)
        }
        let group = try #require(ScrollbackMapPreviewGroup.group(messages, maximumGap: 28, maximumSpan: 96).first)
        let focused = group.fisheye(focusedID: "1")
        #expect(focused.rows.map(\.preview.id) == ["0", "1", "2", "3", "4", "5", "6"])
        #expect(focused.rows.map(\.distance) == [1, 0, 1, 2, 3, 4, 5])
        #expect(focused.earlier == 0 && focused.later == 3)
        let middle = group.fisheye(focusedID: "6")
        #expect(middle.rows.map(\.preview.id) == ["3", "4", "5", "6", "7", "8", "9"])
        #expect(middle.earlier == 3 && middle.later == 0)
        let unfocused = group.fisheye(focusedID: nil)
        #expect(unfocused.rows.map(\.preview.id) == ["3", "4", "5", "6", "7", "8", "9"])
        #expect(unfocused.rows.allSatisfy { $0.distance == nil })
        #expect(ScrollbackMapFisheye.style(distance: 0).size > ScrollbackMapFisheye.style(distance: 1).size)
        #expect(ScrollbackMapFisheye.style(distance: 1).size > ScrollbackMapFisheye.style(distance: 2).size)
        #expect(ScrollbackMapFisheye.style(distance: 2) == ScrollbackMapFisheye.style(distance: 5))
        #expect(ScrollbackMapFisheye.style(distance: 0).lineLimit > 1)
    }

    @MainActor
    @Test func rendersTheFisheyeCard() throws {
        let texts = ["rerun the flaky port tests alone", "ok now bump the timeout? no — find why it hangs",
                     "also check the CI log for run 4077", "ship it once green"]
        let previews = texts.enumerated().map { index, text in
            ScrollbackMapPreview(id: String(index), entry: ScrollbackMapEntry(kind: .input, text: text,
                timestamp: Date.now.timeIntervalSinceReferenceDate - Double(9 - index * 2) * 60, sender: nil),
                y: 140 + Double(index) * 14)
        }
        let groups = ScrollbackMapPreviewGroup.group(previews, maximumGap: 36, maximumSpan: 64)
        try render(ScrollbackMapPreviews(groups: groups, height: 330, cardWidth: 180, gap: 48, railCenter: 18,
                                         focusY: 154, maximumShift: 16, focusedID: "1", responseGist: nil,
                                         onSelect: { _ in }),
                   size: CGSize(width: 300, height: 330), named: "scrollback-map-fisheye")
    }

    @MainActor
    @Test func rendersTheSharedFramesAndTheirRailSpans() throws {
        let items: [(row: Int, text: String, age: Double)] = [
            (28, "Check the migration logs", 87300),
            (43, "Look for the first failed statement", 18200),
            (62, "Run it against the copy first", 3620),
            (155, "Can we try the new layout?", 2800),
            (171, "Keep the current colors", 360),
            (241, "Did the simulator test pass?", 90),
        ]
        let viewport = ScrollbackViewport(offset: 220, length: 50, total: 300)
        let marks = items.map { ScrollbackMap.Mark(row: $0.row, kind: .input, eventID: String($0.row)) }
        let entries = Dictionary(uniqueKeysWithValues: items.map {
            (String($0.row), ScrollbackMapEntry(kind: .input, text: $0.text,
                timestamp: Date.now.timeIntervalSinceReferenceDate - $0.age, sender: nil))
        })
        try render(ScrollbackMapOverlay(map: ScrollbackMap(totalRows: 300, marks: marks), viewport: viewport,
                                        entries: entries, gists: .shared, availableHeight: 312, availableWidth: 360,
                                        focusY: 43, scroll: { _ in })
            .padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing),
            size: CGSize(width: 380, height: 332), named: "scrollback-map-grouped")
    }

    @Test("@spec CONTEXT-57.14: When the previewed scrollback message changes, the application shall slide preview cards to their new positions and fade cards that no longer fit out where they stand, keeping unmeasured cards hidden, instead of moving or replacing them instantly. While Reduce Motion is on, the application shall change them without motion.")
    func hiddenCardsFadeWhereTheyStand() {
        let slots = ScrollbackPreviewStack.slots(anchors: [55, 67, 79, 130], heights: [36, 36, 36, nil],
                                                 height: 190, focusY: 67, maximumShift: 16)
        #expect(slots.map(\.visible) == [true, true, false, false])
        #expect(slots.map(\.top) == [22, 64, 61, 130])
        #expect(ScrollbackPreviewStack.animation(reduceMotion: true) == nil)
        #expect(ScrollbackPreviewStack.animation(reduceMotion: false) != nil)
        #expect(ScrollbackMapFisheye.animation(reduceMotion: true) == nil, "Grouped rows resize without motion too")
        #expect(ScrollbackMapFisheye.animation(reduceMotion: false) != nil)
    }

    @MainActor
    @Test func aHiddenCardLeavesThePointerToTheShownCard() async throws {
        func group(_ id: String, y: CGFloat) -> ScrollbackMapPreviewGroup {
            ScrollbackMapPreviewGroup(messages: [ScrollbackMapPreview(id: id,
                entry: ScrollbackMapEntry(kind: .input, text: "Message \(id)", timestamp: nil, sender: nil), y: y)])
        }
        var selected: [String] = []
        // The focused card fits; the next one cannot fit beside it and stays hidden, drawn over it.
        let window = try await settledWindow(showing: ScrollbackMapPreviews(
            groups: [group("shown", y: 70), group("hidden", y: 72)], height: 150, cardWidth: 180, gap: 48,
            railCenter: 18, focusY: 70, maximumShift: 16, focusedID: "shown", responseGist: nil,
            onSelect: { selected.append($0) }), size: CGSize(width: 228, height: 150))
        defer { window.close() }
        let host = try #require(window.contentView)
        func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
        // AppKit applies a native view's pointing-hand cursor rect even where SwiftUI shows nothing.
        #expect(descendants(host).filter { $0 is ScrollbackPreviewButtonInput.InputView }.count == 1,
                "Only the shown card may claim the pointer")
        let location = host.convert(NSPoint(x: 90, y: 70), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
        }
        await waitUntil { !selected.isEmpty }
        #expect(selected == ["shown"])
    }

    @MainActor
    @Test func aGroupCardThatCannotFitAnchorsNoFocusedConnector() async throws {
        let group = ScrollbackMapPreviewGroup(messages: (0..<4).map { index in
            ScrollbackMapPreview(id: String(index), entry: ScrollbackMapEntry(kind: .input,
                text: "Grouped message \(index)", timestamp: nil, sender: nil), y: 20 + CGFloat(index) * 6)
        })
        func anchorsFocusedRow(height: CGFloat) async throws -> Bool? {
            let probe = FocusedRowProbe()
            let window = try await settledWindow(showing: ScrollbackMapPreviews(groups: [group], height: height,
                    cardWidth: 180, gap: 48, railCenter: 18, focusY: 29, maximumShift: 16, focusedID: "1",
                    responseGist: nil, onSelect: { _ in })
                .backgroundPreferenceValue(FocusedRowBounds.self) { anchor in
                    let _ = probe.record(anchor != nil)
                    Color.clear
                }, size: CGSize(width: 228, height: height))
            window.close()
            return probe.anchorsFocusedRow
        }
        #expect(try await anchorsFocusedRow(height: 300) == true)
        #expect(try await anchorsFocusedRow(height: 40) == false, "A hidden card must not start the focused connector")
    }

    @Test func nudgesOnlyTheOverlappingPair() {
        let tops = ScrollbackPreviewStack.tops(anchors: [45, 136, 152, 260], heights: [30, 40, 32, 32],
                                               height: 310, focusY: 77, maximumShift: 24)
        #expect(tops == [30, 103, 149, 244])
    }

    @Test func fitsThePaneAndPrioritizesTheAreaBeingExplored() {
        let tops = ScrollbackPreviewStack.tops(anchors: [5, 75, 140, 148], heights: [35, 35, 50, 30],
                                               height: 138, focusY: 140, maximumShift: .infinity)
        #expect(tops == [nil, 11, 52, 108])
        #expect(ScrollbackPreviewStack.tops(anchors: [10], heights: [40], height: 20, focusY: 10, maximumShift: 16) == [nil])
    }

    @Test func omitsCardsThatWouldNeedLongConnectors() {
        let tops = ScrollbackPreviewStack.tops(anchors: [55, 67, 79, 130], heights: [36, 36, 36, 36],
                                               height: 190, focusY: 67, maximumShift: 16)
        #expect(tops == [22, 64, nil, 112])
    }

    @Test func theFocusedMessageWinsWhenSeveralInputsShareAMark() {
        let tops = ScrollbackPreviewStack.tops(anchors: [70, 70, 70, 70], heights: [36, 36, 36, 36],
                                               height: 150, focusY: 70, maximumShift: 16, focusedIndex: 2)
        #expect(tops == [nil, nil, 52, nil])
    }

    @Test("@spec CONTEXT-57.2: While a scrollback map preview has a message timestamp, the application shall show its elapsed age in whole minutes, hours from one hour, or days from twenty-four hours, and show now for messages less than a minute old.",
          arguments: [(-60.0, "now"), (59, "now"), (60, "1m"), (3599, "59m"), (3600, "1h"),
                      (86399, "23h"), (86400, "1d"), (259200, "3d")])
    func showsCompactRelativeAge(seconds: Double, age: String) {
        for kind in [ScrollbackMap.Kind.input, .peer] {
            let entry = ScrollbackMapEntry(kind: kind, text: "Message", timestamp: 0, sender: "Layout agent")
            let name = kind == .input ? "You" : "Layout agent"
            #expect(entry.heading(relativeTo: Date(timeIntervalSinceReferenceDate: seconds)) == "\(name) · \(age)")
        }
        let undated = ScrollbackMapEntry(kind: .input, text: "Message", timestamp: nil, sender: nil)
        #expect(undated.heading(relativeTo: Date(timeIntervalSinceReferenceDate: 60)) == "You")
    }
}

@Suite("@spec CONTEXT-36: While the Mac scrollback map is visible, the application shall place it in a fixed gutter beside the terminal text spanning the available pane height. While either map is visible, the application shall distinguish human input with orange rounded marks, incoming agent messages with purple square-ended marks, and local agent responses with cyan square-ended marks at rest and during interaction. While the Mac map is idle, the application shall show these marks and a viewport outline without a card background. While a message is in the preview, the application shall outline its mark.")
struct ScrollbackMapAppearanceTests {
    @MainActor
    @Test("@spec CONTEXT-57.13: While a scrollback map preview card is shown, the application shall draw it on a nearly opaque backing lighter than a dark terminal, so terminal text behind the card does not show through.")
    func previewCardsHideTheTerminalBehindThem() throws {
        let card = Color.clear.frame(height: 40)
            .modifier(ScrollbackMapPreviewFrame(width: 120))
            .padding(20)
            .background(Color(red: 1, green: 0, blue: 0))
            .environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: card)
        renderer.scale = 1
        let image = try #require(renderer.cgImage)
        let bitmap = NSBitmapImageRep(cgImage: image)
        let inside = try #require(bitmap.colorAt(x: 80, y: 40)?.usingColorSpace(.sRGB))
        #expect(inside.redComponent - inside.greenComponent < 0.1)
        #expect(inside.greenComponent > 0.18) // lighter than a #282c34 terminal
    }

    @Test func distantMarksRetainTheirColorAndThePreviewMatchesTheMessage() throws {
        let layout = ScrollbackMapLayout(height: 150, totalRows: 150)
        let input = ScrollbackMap.Mark(row: 38, kind: .input, eventID: "input")
        let peer = ScrollbackMap.Mark(row: 39, kind: .peer, eventID: "peer")
        let marks = [input, peer, .init(row: 48, kind: .input, eventID: "nearby"),
                                  .init(row: 119, kind: .input, eventID: "distant")]
        let idle = layout.presentedMarks(marks, width: 9, maximumWidth: 12, focusY: nil)
        let hovered = layout.presentedMarks(marks, width: 9, maximumWidth: 12, focusY: 39, previewedMark: peer)
        #expect(idle.allSatisfy { !$0.isPreviewed })
        #expect(hovered.filter(\.isPreviewed).count == 1)
        let palette = ScrollbackMapPalette(scheme: .dark)
        let environment = EnvironmentValues()
        let distant = try #require(hovered.last)
        #expect(palette.mark(distant.kind, muted: false).resolve(in: environment) == palette.input.resolve(in: environment))
        #expect(hovered.map { $0.frame.midY } == idle.map { $0.frame.midY })
        let selected = try #require(hovered.first)
        #expect(selected.kind == .peer, "A mixed group uses the color of the message in the preview")
        #expect(selected.isPreviewed)
        #expect(selected.cornerRadius == 0)
        #expect(distant.cornerRadius > 0)
    }

    @Test(arguments: [ColorScheme.light, .dark])
    func mobileMarksContrastWithTheirBackingInBothAppearances(scheme: ColorScheme) {
        let palette = ScrollbackMapPalette(scheme: scheme)
        let environment = EnvironmentValues()
        func luminance(_ color: Color) -> Double {
            let c = color.resolve(in: environment)
            return 0.2126 * Double(c.linearRed) + 0.7152 * Double(c.linearGreen) + 0.0722 * Double(c.linearBlue)
        }
        let backing = luminance(palette.backing)
        for color in [palette.input, palette.peer] {
            let mark = luminance(color)
            #expect((max(mark, backing) + 0.05) / (min(mark, backing) + 0.05) >= 4.5)
        }
    }
}

@Suite("@spec CONTEXT-57: While the user hovers over, browses, or scrubs the scrollback map, the application shall magnify nearby marks inward and along the strip without overlapping other marks or changing their vertical centers, the map height, or the navigation scale. If Reduce Motion is on, then the application shall expand and collapse the mobile map without animation.")
struct ScrollbackMapFixedPositionTests {
    @Test(arguments: [63.0, 138.0, 380.0])
    func drawingAndNavigationUseTheSameLinearScale(height: CGFloat) {
        let layout = ScrollbackMapLayout(height: height, totalRows: 1000)
        let target = ScrollbackMap.Mark(row: 700, kind: .input, eventID: "target")
        let y = height * 0.7
        #expect(layout.tapTarget(in: ScrollbackMap(totalRows: 1000, marks: [target]), atY: y) == target)
        #expect(layout.scrubTopRow(atY: y + 0.0001, viewportLength: 40) == 680)
        #expect(layout.row(forY: height) == 999)
    }

    @Test func magnificationFollowsThePointerWithoutMovingTargets() throws {
        let layout = ScrollbackMapLayout(height: 150, totalRows: 150)
        let marks = [20, 26, 43, 120].map { ScrollbackMap.Mark(row: $0, kind: .input, eventID: "\($0)") }
        func bars(near focus: CGFloat?) -> [CGRect] {
            layout.presentedMarks(marks, width: 9, maximumWidth: 26, focusY: focus).map(\.frame)
        }
        let idle = bars(near: nil)
        let early = bars(near: 20)
        let later = bars(near: 43)
        try #require(idle.count == 4 && early.count == 4 && later.count == 4)
        #expect(early.map(\.midY) == idle.map(\.midY))
        #expect(later.map(\.midY) == idle.map(\.midY))
        #expect(early[0].width > idle[0].width * 2 && early[0].height > idle[0].height)
        #expect(early[0].width > early[1].width)
        #expect(early[0].maxX <= 9 / 2, "Wide marks grow into the terminal side of the rail")
        #expect(later[2].height > idle[2].height * 2 && later[2].height > early[2].height)
        #expect(early[3] == idle[3] && later[3] == idle[3])
        #expect(layout.scrubTopRow(atY: early[0].midY, viewportLength: 10) == 15)
    }

    @Test func magnifiedMarksStayInsideTheStripAndApartInDenseRegions() {
        let layout = ScrollbackMapLayout(height: 42, totalRows: 42)
        let marks = stride(from: 0, through: 42, by: 3).map {
            ScrollbackMap.Mark(row: $0, kind: .peer, eventID: "\($0)")
        }
        for focus in [CGFloat(0), 21, 42] {
            let bars = layout.presentedMarks(marks, width: 8, maximumWidth: 8, focusY: focus).map(\.frame)
            #expect(bars.allSatisfy { $0.minY >= 0 && $0.maxY <= 42 && $0.width <= 8 })
            #expect(zip(bars, bars.dropFirst()).allSatisfy { $0.maxY <= $1.minY })
        }
    }

    @Test func reduceMotionDropsTheMobileExpansionAnimation() {
        #expect(ScrollbackMapLayout.interactionAnimation(reduceMotion: true) == nil)
        #expect(ScrollbackMapLayout.interactionAnimation(reduceMotion: false) != nil)
    }
}

@Test("@spec CONTEXT-37: While GrafttyMobile shows the scrollback map on the focused agent pane, the application shall place the card below the pane's floating top-right controls, including the Worktree context button, so the card and the controls never overlap.", arguments: [44.0, 96.0, 148.0])
func scrollbackMapClearsMobileControls(controlsHeight: Double) {
    let controlsTop: CGFloat = 12
    let controls = CGRect(x: 300, y: controlsTop, width: 44, height: controlsHeight)
    let top = ScrollbackMapLayout.topInset(belowControlsAt: controlsTop, controlsHeight: controlsHeight)
    let card = CGRect(x: 310, y: top, width: ScrollbackMapLayout.cardSize.width, height: ScrollbackMapLayout.cardSize.height)
    #expect(!card.intersects(controls))
    #expect(top - controls.maxY == 8)
}

@MainActor
@Suite("@spec CONTEXT-49: While the mobile scrollback map is idle, the application shall show an eight-point strip flush with the pane's right edge. While the map is visible, the application shall accept touches 28 points in from that edge while it is idle and 44 points in while it is expanded, and run the map the full height of the terminal it belongs to, following that height as the keyboard shows and hides. While the map is browsed, held, dragged, or hovered, the application shall expand it inward. When the interaction ends or is cancelled, the application shall collapse the card.")
struct ScrollbackMapMobileCollapseTests {
    @Test func idleAndExpandedCardsKeepTheSameTouchWidth() throws {
        let timeline = sampleTimeline()
        let map = ScrollbackMap.locate(ScrollbackMap.messages(in: timeline), rows: sampleRows())
        let viewport = ScrollbackViewport(offset: 520, length: 60, total: 600)
        for active in [false, true] {
            let overlay = ScrollbackMapOverlay(map: map, viewport: viewport,
                entries: ScrollbackMapEntry.entries(in: timeline), gists: .shared,
                focusY: active ? 70 : nil, scroll: { _ in })
            let host = NSHostingView(rootView: overlay.mobileInputCard)
            #expect(host.fittingSize.width == 44)
            #expect(host.fittingSize.height == 150)
            try render(overlay.mobileInputCard.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing),
                       size: CGSize(width: 390, height: 240), named: active ? "scrollback-map-mobile-expanded" : "scrollback-map-mobile-collapsed")
        }
    }

    @Test func theMapRunsTheHeightItIsGiven() {
        let timeline = sampleTimeline()
        let map = ScrollbackMap.locate(ScrollbackMap.messages(in: timeline), rows: sampleRows())
        let viewport = ScrollbackViewport(offset: 520, length: 60, total: 600)
        for height: CGFloat in [420, 260] {
            let overlay = ScrollbackMapOverlay(map: map, viewport: viewport, entries: ScrollbackMapEntry.entries(in: timeline),
                                               availableHeight: height, scroll: { _ in })
            #expect(NSHostingView(rootView: overlay.mobileInputCard).fittingSize.height == height)
        }
    }

    @Test func presentationExpandsOnlyInward() {
        let idle = ScrollbackMapLayout.mobileCardFrame(expansion: 0, height: 150)
        let active = ScrollbackMapLayout.mobileCardFrame(expansion: 1, height: 150)
        #expect(idle == CGRect(x: 36, y: 0, width: 8, height: 150))
        #expect(active == CGRect(x: 4, y: 0, width: 34, height: 150))
        #expect(idle.minY == active.minY)
        #expect(ScrollbackMapLayout.stripY(forCardY: 70) == 64)
    }
}

@MainActor
struct ScrollbackMapTileRailTests {
    @Test("@spec CONTEXT-57.15: When a user activates a step on an agent's card, the application shall put that agent on stage and scroll its terminal to the message nearest that step in time, trying again until the staged terminal has mounted and loaded it.")
    func aStagedJumpRetriesUntilTheMessageIsRevealed() async {
        var calls = 0
        let revealed = await StagedMessageReveal.reveal(attempts: 5, sleep: { _ in }) {
            calls += 1
            return calls == 3
        }
        #expect(revealed)
        #expect(calls == 3)

        calls = 0
        let gaveUp = await StagedMessageReveal.reveal(attempts: 4, sleep: { _ in }) { calls += 1; return false }
        #expect(!gaveUp)
        #expect(calls == 4)
    }

    @Test func aStagedJumpStopsWhenCancelled() async {
        var calls = 0
        let task = Task { @MainActor in
            await StagedMessageReveal.reveal(attempts: 50, sleep: { _ in withUnsafeCurrentTask { $0?.cancel() } }) {
                calls += 1
                return false
            }
        }
        #expect(await task.value == false)
        #expect(calls == 1)
    }

    @Test func aModelShownTwiceKeepsScanningUntilBothHide() async {
        let terminal = FakeScrollback(rows: sampleRows())
        let model = ScrollbackMapModel(terminal: terminal, debounce: .zero)
        model.update(timeline: sampleTimeline())
        model.setVisible(true, for: "stage")
        model.setVisible(true, for: "tile")
        model.setVisible(false, for: "stage")
        await waitUntil { model.map != nil }
        #expect(model.map?.marks.count == 3)
        model.setVisible(false, for: "tile")
        let reads = terminal.reads
        model.terminalHistoryDidChange()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(terminal.reads == reads)
    }

    /// The phone's rail keeps a 44-point touch width in a tile's 16-point slot,
    /// so it must spill inward over the tile, never past its right edge.
    @Test func aRailWiderThanItsSlotStaysOnTheSlotsTrailingEdge() async throws {
        _ = NSApplication.shared
        var history = WorktreeHistory()
        var rows = Array(repeating: "", count: 400)
        rows[100] = "> A distinct message for the rail"
        history.record(.init(text: "A distinct message for the rail", at: start))
        let transcript = FakeScrollback(rows: rows)
        let model = ScrollbackMapModel(terminal: transcript, debounce: .zero)
        let rail = ScrollbackMapOverlayHost(model: model, timeline: .init(history: history, brief: nil))
        let host = NSHostingView(rootView: MapTerminalRepresentable(view: MapTerminalFixture()).overlay(alignment: .topTrailing) {
            rail.frame(width: 8, height: 120)
        })
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 60, height: 200),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        await waitUntil { model.map?.marks.isEmpty == false }
        func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
        await waitUntil {
            host.layoutSubtreeIfNeeded()
            return descendants(host).contains { $0 is ScrollbackMapPointerView }
        }
        let pointer = try #require(descendants(host).compactMap { $0 as? ScrollbackMapPointerView }.first,
                                   "marks \(model.map?.marks.count ?? -1), views \(descendants(host).map { "\(type(of: $0))" })")
        let frame = pointer.convert(pointer.bounds, to: host)
        #expect(frame.width == ScrollbackMapLayout.macGutterWidth)
        #expect(frame.maxX == 60, "The rail ends at \(frame.maxX), past its slot's right edge at 60")
    }

}

@MainActor
@Suite("@spec CONTEXT-38: While the agent pane is visible, the application shall rebuild its scrollback map after about a second without timeline or scrollback size changes, ignore scroll-only viewport changes, rescan when a check every five seconds finds that the oldest scrollback row changed because output at the scrollback limit evicted rows, and not scan the scrollback while the pane is hidden.")
struct ScrollbackMapRebuildTests {
    @Test("@spec PERF-1.39: When the Mac builds a map of terminal history, the application shall decode captured scrollback rows off the main thread so typing can continue.")
    func decodesCapturedScrollbackOffMain() async {
        final class Terminal: TerminalScrollback {
            func firstRowText() -> String? { nil }
            func scroll(toRow row: Int) {}
            func scrollbackRows(limit: Int) -> ScrollbackRows? {
                Issue.record("The map requested synchronous row decoding")
                return nil
            }
            func captureScrollback(limit: Int) -> @Sendable () -> ScrollbackRows? {
                let snapshot = ScrollbackRows(rows: sampleRows(), firstRow: 0, totalRows: 600)
                return {
                    #expect(!Thread.isMainThread)
                    return snapshot
                }
            }
        }
        let terminal = Terminal()
        let timeline = sampleTimeline()
        let model = ScrollbackMapModel(terminal: terminal, debounce: .zero)
        defer { model.setVisible(false) }
        model.update(timeline: timeline)
        model.setVisible(true)
        await waitUntil { model.map != nil }
        #expect(model.map?.marks.count == 3)
        let jumpMap = await terminal.scrollbackMap(for: ScrollbackMap.messages(in: timeline))
        #expect(jumpMap?.marks == model.map?.marks)
    }

    @Test("@spec CONTEXT-57.10: When a quiet agent terminal becomes readable or installs same-sized history, the application shall locate its existing messages without waiting for another prompt.")
    func quietTerminalBecomesReadable() async throws {
        let terminal = FakeScrollback(rows: sampleRows())
        terminal.ready = false
        let model = ScrollbackMapModel(terminal: terminal, debounce: .zero, evictionCheckInterval: .milliseconds(10))
        model.update(timeline: sampleTimeline())
        model.setVisible(true)
        defer { model.setVisible(false) }
        await waitUntil { terminal.reads > 0 }
        terminal.ready = true
        await waitUntil { model.map?.marks.count == 3 }
        #expect(model.map?.marks.count == 3)
        terminal.rows.swapAt(40, 50)
        model.terminalHistoryDidChange()
        await waitUntil { model.map?.marks.first?.row == 50 }
        #expect(model.map?.marks.first?.row == 50)
    }

    @Test("@spec CONTEXT-57.9: When a paired Codex pane on iPhone has scanned its loaded rows without finding a message and older history is available, the application shall offer a control to load an earlier page and replace it with the rail when it finds a message.")
    func loadEarlierPageFromEmptyRail() async throws {
        let terminal = FakeScrollback(rows: ["• Reading the logs."])
        let model = ScrollbackMapModel(terminal: terminal, debounce: .zero)
        let timeline = WorktreeTimeline(history: nil, brief: nil)
        let agent = AgentSessionInfo(id: "agent", name: "agent", provider: "codex", status: "running", sessionName: "pane")
        let recovery = try #require(ScrollbackMapRecovery.pairedCodex(agent))
        let host = ScrollbackMapOverlayHost(model: model, timeline: timeline, recovery: recovery, loadEarlier: {
            terminal.rows.insert(contentsOf: ["› Please check", ""], at: 0)
            model.update(viewport: .init(offset: 2, length: 1, total: 3))
        })
        #expect(host.earlierHistoryAction == nil)
        model.update(timeline: timeline, recovery: recovery)
        model.setVisible(true)
        await waitUntil { model.map != nil }
        #expect(ScrollbackMapOverlayHost(model: model, timeline: timeline).earlierHistoryAction == nil)
        let load = try #require(host.earlierHistoryAction)
        load()
        await waitUntil { model.map?.marks.first?.row == 0 }
        #expect(model.map?.marks.count == 1)
        #expect(host.earlierHistoryAction == nil)
    }

    @Test("@spec CONTEXT-57.8: When a paired Codex pane shows a submitted user prompt missing from the host timeline, the application shall mark its loaded terminal row and show its text, excluding the editable composer and generated notices.")
    func pairedCodexRecoversSubmittedPrompts() async throws {
        let terminal = FakeScrollback(rows: [
            "› <graftty-forge-message provider=\"github\">", "  CI changed", "  </graftty-forge-message>", "", "• Checking CI.",
            "› install this on my iPhone", "", "• Installed.",
            "› the rail isn't appearing in this codex", "  session on iPhone", "", "• Checking the rail.",
            "› still typing", "", "  GPT-6 · context"
        ])
        let model = ScrollbackMapModel(terminal: terminal, debounce: .zero)
        let agent = AgentSessionInfo(id: "agent", name: "agent", provider: "codex", status: "running", sessionName: "codex-pane")
        let recovery = try #require(ScrollbackMapRecovery.pairedCodex(agent))
        model.update(timeline: WorktreeTimeline(history: nil, brief: nil),
                     recovery: recovery)
        model.setVisible(true)
        await waitUntil { model.map != nil }
        let marks = try #require(model.map?.marks)
        #expect(marks.map(\.row) == [5, 8])
        #expect(marks.compactMap { model.entries[$0.id]?.text } ==
                ["install this on my iPhone", "the rail isn't appearing in this codex session on iPhone"])
        #expect(marks.allSatisfy { model.entries[$0.id]?.timestamp == nil })

        var captured = WorktreeHistory()
        let input = WorktreeHistory.UserInput(text: "install this on my iPhone", at: start, runtime: "codex")
        captured.record(input)
        model.update(timeline: WorktreeTimeline(history: captured, brief: nil), recovery: recovery)
        await waitUntil { model.map?.row(for: input.id.uuidString) != nil }
        #expect(model.map?.marks.map(\.row) == [5, 8])
        #expect(model.entries[input.id.uuidString]?.timestamp == input.timestamp)
    }

    @Test("@spec CONTEXT-57.5: While a local Codex pane displays submitted prompts, the application shall mark matching prompts from its saved conversation even when captured agent replies already match, preserving captured marks and showing each prompt row once.", arguments: [false, true])
    func supplementsCapturedMarksWithSubmittedPrompts(hasCapturedInput: Bool) async {
        var rows = sampleRows()
        rows[40] = "› open a pr for the sidebar fix"
        rows[560] = "› keep going, this is not security related"
        rows[580] = "• The user said: keep going, this is not security related"
        let terminal = FakeScrollback(rows: rows)
        let model = ScrollbackMapModel(terminal: terminal, debounce: .zero)
        var captured = WorktreeHistory()
        if hasCapturedInput { captured.record(.init(text: "open a pr for the sidebar fix", at: start)) }
        captured.record(WorktreeHistory.AgentResponse(id: "reply", text: rows[300], at: start.addingTimeInterval(600), runtime: "codex"))
        model.update(timeline: WorktreeTimeline(history: captured, brief: nil),
                     recovery: .init(id: "local-codex", load: { sampleTimeline() }))
        model.setVisible(true)
        await waitUntil { model.map != nil }
        #expect(model.map?.marks.map(\.row) == [40, 300, 560])
        #expect(model.map?.marks.map(\.kind) == [.input, .peer, .input])
        #expect(model.map?.row(for: "reply") == 300)
        #expect(terminal.reads == 1)
    }

    @Test func hiddenPaneNeverScans() async {
        let terminal = FakeScrollback(rows: sampleRows())
        let model = ScrollbackMapModel(terminal: terminal, debounce: .milliseconds(20))
        model.update(timeline: sampleTimeline())
        model.update(viewport: ScrollbackViewport(offset: 0, length: 40, total: 600))
        try? await Task.sleep(for: .milliseconds(120))
        #expect(terminal.reads == 0)
        #expect(model.map == nil)
    }

    @Test func visiblePaneScansOnceAfterChangesSettle() async {
        let terminal = FakeScrollback(rows: sampleRows())
        let model = ScrollbackMapModel(terminal: terminal, debounce: .milliseconds(60))
        model.update(timeline: sampleTimeline())
        model.setVisible(true)
        for total in 600..<610 { model.update(viewport: ScrollbackViewport(offset: total - 40, length: 40, total: total)) }
        await waitUntil { model.map != nil }
        #expect(terminal.reads == 1, "A burst of scrollback growth scans once")
        #expect(model.map?.marks.count == 3)
        #expect(model.entries.count == 3)

        for offset in [0, 100, 200] { model.update(viewport: ScrollbackViewport(offset: offset, length: 40, total: 609)) }
        try? await Task.sleep(for: .milliseconds(150))
        #expect(terminal.reads == 1, "Scrolling alone does not rescan")
        #expect(model.viewport.offset == 200)

        model.update(viewport: ScrollbackViewport(offset: 200, length: 40, total: 700))
        model.setVisible(false)
        try? await Task.sleep(for: .milliseconds(150))
        #expect(terminal.reads == 1, "Hiding the pane cancels a pending scan")
    }

    @Test func evictionAtTheScrollbackLimitRescans() async {
        // Distinct filler rows, so the oldest row changes when output evicts rows.
        var rows = sampleRows().enumerated().map { $1 == "⏺ working…" ? "⏺ step \($0)" : $1 }
        let terminal = FakeScrollback(rows: rows)
        let model = ScrollbackMapModel(terminal: terminal, debounce: .milliseconds(10),
                                       evictionCheckInterval: .milliseconds(30))
        model.update(timeline: sampleTimeline())
        model.update(viewport: ScrollbackViewport(offset: 560, length: 40, total: 600))
        model.setVisible(true)
        await waitUntil { model.map != nil }
        #expect(model.map?.marks.map(\.row).sorted() == [40, 300, 560])

        // At the limit, 30 new rows evict the 30 oldest; the total and viewport stay put.
        rows = Array(rows.dropFirst(30)) + (0..<30).map { "⏺ new step \($0)" }
        terminal.rows = rows
        await waitUntil { model.map?.marks.map(\.row).sorted() == [10, 270, 530] }
        #expect(model.map?.marks.map(\.row).sorted() == [10, 270, 530], "Marks follow the evicted rows")
        #expect(terminal.reads == 2)

        model.setVisible(false)
        let checks = terminal.firstRowReads
        terminal.rows = Array(rows.dropFirst(30)) + (0..<30).map { "⏺ later step \($0)" }
        try? await Task.sleep(for: .milliseconds(150))
        #expect(terminal.firstRowReads == checks, "A hidden pane stops checking")
        #expect(terminal.reads == 2)
    }

    @Test("@spec CONTEXT-38.1: While output keeps evicting rows during the scrollback map's debounce interval, the application shall defer eviction-triggered captures until the oldest row settles.", arguments: [true, false])
    func streamingEvictionsWaitForAQuietOldestRow(initialCaptureSucceeds: Bool) async throws {
        let terminal = FakeScrollback(rows: sampleRows())
        terminal.ready = initialCaptureSucceeds
        terminal.oldestRowOnRead = { _ in "before eviction" }
        let model = ScrollbackMapModel(terminal: terminal, debounce: .milliseconds(10),
                                       evictionCheckInterval: .milliseconds(30))
        model.update(timeline: sampleTimeline())
        model.setVisible(true)
        defer { model.setVisible(false) }
        await waitUntil { terminal.reads > 0 }
        try #require(terminal.reads == 1)

        terminal.oldestRowOnRead = { "oldest row \($0)" }
        let initialChecks = terminal.firstRowReads
        await waitUntil { terminal.firstRowReads >= initialChecks + 6 }
        #expect(terminal.firstRowReads >= initialChecks + 6)
        #expect(terminal.reads == 1)

        terminal.oldestRowOnRead = nil
        terminal.ready = true
        terminal.rows.swapAt(40, 50)
        await waitUntil { model.map?.marks.first?.row == 50 }
        #expect(model.map?.marks.first?.row == 50)
        #expect(terminal.reads == 2)
    }

    @Test func evictionSettlingOnAnotherCopyOfTheOriginalRowStillRescans() async {
        let terminal = FakeScrollback(rows: sampleRows())
        let model = ScrollbackMapModel(terminal: terminal, debounce: .milliseconds(10),
                                       evictionCheckInterval: .milliseconds(30))
        model.update(timeline: sampleTimeline())
        model.setVisible(true)
        defer { model.setVisible(false) }
        await waitUntil { model.map != nil }
        let nextCheck = terminal.firstRowReads + 1
        let original = terminal.rows[0]
        terminal.oldestRowOnRead = { $0 == nextCheck ? "evicted" : original }
        terminal.rows.removeFirst()
        terminal.rows.append("new output")
        await waitUntil { model.map?.marks.first?.row == 39 }
        #expect(model.map?.marks.first?.row == 39)
        #expect(terminal.reads == 2)
    }

    @Test func timelineChangeRescans() async {
        let terminal = FakeScrollback(rows: sampleRows())
        let model = ScrollbackMapModel(terminal: terminal, debounce: .milliseconds(10))
        model.setVisible(true)
        model.update(timeline: WorktreeTimeline(history: nil, brief: nil))
        try? await Task.sleep(for: .milliseconds(60))
        #expect(terminal.reads == 0, "A timeline without messages has nothing to locate")
        model.update(timeline: sampleTimeline())
        await waitUntil { model.map != nil }
        #expect(terminal.reads == 1)
    }

    @Test("@spec CONTEXT-38.2: While a visible agent pane appends output or new messages without reflow, eviction, or history replacement, the application shall preserve previously located scrollback map marks and avoid full reads of unchanged older scrollback, falling back to a full scan after reflow, eviction, or history recovery.")
    func incrementalAppendAndFullRescanTriggers() async throws {
        var rows = sampleRows()
        rows[560] = "⏺ working…"
        rows[500] = "> keep going, this is not security related"
        let terminal = FakeScrollback(rows: rows)
        var columns = 80
        let viewportLength = 40
        var discardGen: UInt64 = 1
        var reflowGen: UInt64 = 1
        var prependGen: UInt64 = 1
        let screenGen: UInt64 = 1
        terminal.stateProvider = { [weak terminal] in
            guard let terminal, terminal.ready else { return nil }
            return ScrollbackState(
                totalRows: terminal.rows.count,
                viewportLength: viewportLength,
                columns: columns,
                historyDiscardGeneration: discardGen,
                historyReflowGeneration: reflowGen,
                historyPrependGeneration: prependGen,
                screenGeneration: screenGen
            )
        }
        var history = WorktreeHistory()
        let firstInput = WorktreeHistory.UserInput(text: "open a pr for the sidebar fix", at: start)
        let peerMsg = WorktreeHistory.UserInput(
            text: "<graftty-peer-message agent=\"/repo/layout#claude\">The layout agent finished checking every split view and found no regressions in the sidebar.</graftty-peer-message>",
            at: start.addingTimeInterval(600))
        let secondInput = WorktreeHistory.UserInput(text: "keep going, this is not security related", at: start.addingTimeInterval(1200))
        history.record(firstInput)
        history.record(peerMsg)
        history.record(secondInput)

        let model = ScrollbackMapModel(terminal: terminal, debounce: .milliseconds(10), evictionCheckInterval: .milliseconds(25))
        defer { model.setVisible(false) }
        model.update(timeline: WorktreeTimeline(history: history, brief: nil))
        model.update(viewport: ScrollbackViewport(offset: 560, length: viewportLength, total: terminal.rows.count))
        model.setVisible(true)
        await waitUntil { model.map != nil }
        #expect(terminal.reads == 1)
        #expect(terminal.firstRowReads == 0, "O(1) discard generation avoids decompressing row 0")
        #expect(model.map?.marks.map(\.row) == [40, 300, 500])

        // 1. Pure output append: all messages are already locked in immutable history (< 560).
        // Zero additional scrollback reads should occur while marks stay preserved and totalRows advances.
        terminal.rows.append(contentsOf: (0..<500).map { "output line \($0)" })
        model.update(viewport: ScrollbackViewport(offset: 1060, length: viewportLength, total: terminal.rows.count))
        await waitUntil { model.map?.totalRows == 1100 }
        try? await Task.sleep(for: .milliseconds(60))
        #expect(terminal.reads == 1, "Pure append with all messages already locked must not re-read unchanged scrollback")
        #expect(terminal.firstRowReads == 0)
        #expect(model.map?.marks.map(\.row) == [40, 300, 500])

        // 2. Visibility toggle with unchanged scrollback must not re-read scrollback.
        model.setVisible(false)
        model.setVisible(true)
        try? await Task.sleep(for: .milliseconds(60))
        #expect(terminal.reads == 1, "Re-showing unchanged scrollback must not trigger a full read")

        // 3. Appending a new message reads only the tail slice (not from row 0) and keeps prior marks.
        let thirdInput = WorktreeHistory.UserInput(text: "please verify the incremental scrollback reader", at: start.addingTimeInterval(1800))
        history.record(thirdInput)
        terminal.rows.append("> please verify the incremental scrollback reader")
        terminal.rows.append(contentsOf: (0..<100).map { "after prompt \($0)" })
        model.update(timeline: WorktreeTimeline(history: history, brief: nil))
        model.update(viewport: ScrollbackViewport(offset: terminal.rows.count - viewportLength, length: viewportLength, total: terminal.rows.count))
        await waitUntil { model.map?.row(for: thirdInput.id.uuidString) == 1100 }
        #expect(terminal.reads == 2)
        let incrementalRange = try #require(terminal.readRanges.last)
        #expect(incrementalRange.lowerBound > 400, "Incremental read must skip older unchanged rows, got \(incrementalRange)")
        #expect(model.map?.marks.map(\.row) == [40, 300, 500, 1100])

        // 4. Reflow (width change / reflow generation) must perform a full rescan from row 0.
        columns = 100
        reflowGen += 1
        terminal.rows.swapAt(40, 45)
        model.update(viewport: ScrollbackViewport(offset: terminal.rows.count - viewportLength, length: viewportLength, total: terminal.rows.count + 1))
        terminal.rows.append("reflow tail")
        await waitUntil { model.map?.row(for: firstInput.id.uuidString) == 45 }
        #expect(terminal.readRanges.last?.lowerBound == 0, "Reflow must trigger a full rescan")
        #expect(model.map?.marks.map(\.row) == [45, 300, 500, 1100])

        // 5. Eviction detected via O(1) historyDiscardGeneration without calling firstRowText().
        terminal.rows = Array(terminal.rows.dropFirst(15)) + (0..<15).map { "evict tail \($0)" }
        discardGen += 1
        await waitUntil { model.map?.row(for: firstInput.id.uuidString) == 30 }
        #expect(terminal.firstRowReads == 0, "Eviction check must use discard generation rather than firstRowText()")
        #expect(terminal.readRanges.last?.lowerBound == 0, "Eviction must trigger a full rescan")
        #expect(model.map?.marks.map(\.row) == [30, 285, 485, 1085])

        // 6. History prepend / recovery shifts rows down and triggers a full rescan.
        terminal.rows.insert(contentsOf: (0..<20).map { "prepended \($0)" }, at: 0)
        prependGen += 1
        model.update(viewport: ScrollbackViewport(offset: terminal.rows.count - viewportLength, length: viewportLength, total: terminal.rows.count))
        await waitUntil { model.map?.row(for: firstInput.id.uuidString) == 50 }
        #expect(terminal.readRanges.last?.lowerBound == 0, "History prepend must trigger a full rescan")
        #expect(model.map?.marks.map(\.row) == [50, 305, 505, 1105])
        #expect(terminal.firstRowReads == 0)
    }

    @Test func pairedCodexIncrementalAppendPreservesEarlierRenderedPromptsAndFindsNewOnes() async throws {
        var rows = [
            "› first codex question on iphone", "", "• First answer.",
        ] + Array(repeating: "log line", count: 80) + [
            "› still typing", "", "  GPT-6 · context",
        ]
        let terminal = FakeScrollback(rows: rows)
        let discardGen: UInt64 = 1
        terminal.stateProvider = { [weak terminal] in
            guard let terminal else { return nil }
            return ScrollbackState(totalRows: terminal.rows.count, viewportLength: 20, columns: 80,
                                   historyDiscardGeneration: discardGen, historyReflowGeneration: 1,
                                   historyPrependGeneration: 1, screenGeneration: 1)
        }
        let model = ScrollbackMapModel(terminal: terminal, debounce: .milliseconds(10), evictionCheckInterval: .milliseconds(25))
        defer { model.setVisible(false) }
        let agent = AgentSessionInfo(id: "agent", name: "agent", provider: "codex", status: "running", sessionName: "codex-pane")
        let recovery = try #require(ScrollbackMapRecovery.pairedCodex(agent))
        model.update(timeline: WorktreeTimeline(history: nil, brief: nil), recovery: recovery)
        model.update(viewport: ScrollbackViewport(offset: rows.count - 20, length: 20, total: rows.count))
        model.setVisible(true)
        await waitUntil { model.map != nil }
        #expect(model.map?.marks.map(\.row) == [0])
        #expect(terminal.reads == 1)

        // Submit the second prompt in the tail and append output.
        rows[rows.count - 3] = "› second submitted codex prompt"
        rows[rows.count - 1] = "• Working on second prompt."
        rows.append(contentsOf: Array(repeating: "more output", count: 60))
        terminal.rows = rows
        model.update(viewport: ScrollbackViewport(offset: rows.count - 20, length: 20, total: rows.count))
        await waitUntil { model.map?.marks.count == 2 }
        #expect(model.map?.marks.map(\.row) == [0, 83])
        #expect(model.entries["codex-rendered:0"]?.text == "first codex question on iphone")
        #expect(model.entries["codex-rendered:83"]?.text == "second submitted codex prompt")
        let tailRange = try #require(terminal.readRanges.last)
        #expect(tailRange.lowerBound > 0, "Paired Codex append should read only the tail slice, got \(tailRange)")
    }

    @Test func streamingEvictionsWithDiscardGenerationDeferUntilSettled() async throws {
        let terminal = FakeScrollback(rows: sampleRows())
        var discardGen: UInt64 = 1
        var streaming = false
        var stateReads = 0
        terminal.stateProvider = { [weak terminal] in
            guard let terminal, terminal.ready else { return nil }
            stateReads += 1
            if streaming { discardGen += 1 }
            return ScrollbackState(
                totalRows: terminal.rows.count,
                viewportLength: 40,
                columns: 80,
                historyDiscardGeneration: discardGen,
                historyReflowGeneration: 1,
                historyPrependGeneration: 1,
                screenGeneration: 1
            )
        }
        let model = ScrollbackMapModel(terminal: terminal, debounce: .milliseconds(15), evictionCheckInterval: .milliseconds(25))
        defer { model.setVisible(false) }
        model.update(timeline: sampleTimeline())
        model.update(viewport: ScrollbackViewport(offset: 560, length: 40, total: terminal.rows.count))
        model.setVisible(true)
        await waitUntil { model.map != nil }
        try #require(terminal.reads == 1)
        #expect(terminal.firstRowReads == 0)

        // While evictions keep incrementing discardGen during the debounce window,
        // no capture should fire even across multiple eviction-check ticks.
        streaming = true
        let startChecks = stateReads
        await waitUntil { stateReads >= startChecks + 6 }
        #expect(terminal.reads == 1)
        #expect(terminal.firstRowReads == 0)

        // Once evictions settle, a full rescan fires and updates the shifted rows.
        streaming = false
        terminal.rows.swapAt(40, 50)
        await waitUntil { model.map?.marks.first?.row == 50 }
        #expect(model.map?.marks.first?.row == 50)
        #expect(terminal.reads == 2)
        #expect(terminal.firstRowReads == 0)
    }

    @Test func localCodexRecoveryRescansWhenSavedTranscriptAddsPrompt() async throws {
        var rows = sampleRows()
        rows[40] = "› open a pr for the sidebar fix"
        rows[500] = "› keep going, this is not security related"
        rows[560] = "⏺ working…"
        let terminal = FakeScrollback(rows: rows)
        terminal.stateProvider = { [weak terminal] in
            guard let terminal else { return nil }
            return ScrollbackState(totalRows: terminal.rows.count, viewportLength: 40, columns: 80,
                                   historyDiscardGeneration: 1, historyReflowGeneration: 1,
                                   historyPrependGeneration: 1, screenGeneration: 1)
        }
        final class SavedBox: @unchecked Sendable {
            var history = WorktreeHistory()
        }
        let savedBox = SavedBox()
        savedBox.history.record(.init(text: "open a pr for the sidebar fix", at: start))
        var captured = WorktreeHistory()
        captured.record(WorktreeHistory.AgentResponse(id: "reply", text: rows[300], at: start.addingTimeInterval(600), runtime: "codex"))
        let model = ScrollbackMapModel(terminal: terminal, debounce: .milliseconds(10), evictionCheckInterval: .milliseconds(25))
        defer { model.setVisible(false) }
        model.update(timeline: WorktreeTimeline(history: captured, brief: nil),
                     recovery: .init(id: "local-codex", load: { WorktreeTimeline(history: savedBox.history, brief: nil) }))
        model.update(viewport: ScrollbackViewport(offset: 560, length: 40, total: terminal.rows.count))
        model.setVisible(true)
        await waitUntil { model.map != nil }
        #expect(model.map?.marks.map(\.row) == [40, 300])
        #expect(terminal.reads == 1)

        // Output appends without a saved transcript change: incremental tail read keeps old marks.
        terminal.rows.append(contentsOf: Array(repeating: "stream line", count: 80))
        model.update(viewport: ScrollbackViewport(offset: terminal.rows.count - 40, length: 40, total: terminal.rows.count))
        await waitUntil { model.map?.totalRows == 680 }
        #expect(terminal.reads == 2)
        #expect((terminal.readRanges.last?.lowerBound ?? 0) > 400)
        #expect(model.map?.marks.map(\.row) == [40, 300])

        // Saved transcript gains a prompt that appeared earlier in history: triggers full rescan.
        savedBox.history.record(.init(text: "keep going, this is not security related", at: start.addingTimeInterval(1200)))
        terminal.rows.append("trigger append")
        model.update(viewport: ScrollbackViewport(offset: terminal.rows.count - 40, length: 40, total: terminal.rows.count))
        await waitUntil { model.map?.marks.map(\.row) == [40, 300, 500] }
        #expect(model.map?.marks.map(\.row) == [40, 300, 500])
        #expect(terminal.readRanges.last?.lowerBound == 0)
    }

    @Test func activeAreaMessageAppendScreenGenerationAndFallbackIncremental() async throws {
        // 1. When the last located mark is inside the mutable active area (>= stableHistoryEnd),
        // appending a new message scans from stableHistoryEnd - overlap rather than locking the active mark.
        var rows = sampleRows()
        rows[580] = "> keep going, this is not security related" // inside active area [560..600)
        rows[500] = "filler"
        let terminal = FakeScrollback(rows: rows)
        var screenGen: UInt64 = 1
        terminal.stateProvider = { [weak terminal] in
            guard let terminal else { return nil }
            return ScrollbackState(
                totalRows: terminal.rows.count,
                viewportLength: 40,
                columns: 80,
                historyDiscardGeneration: 1,
                historyReflowGeneration: 1,
                historyPrependGeneration: 1,
                screenGeneration: screenGen
            )
        }
        var history = WorktreeHistory()
        let firstInput = WorktreeHistory.UserInput(text: "open a pr for the sidebar fix", at: start)
        let activeInput = WorktreeHistory.UserInput(text: "keep going, this is not security related", at: start.addingTimeInterval(600))
        history.record(firstInput)
        history.record(activeInput)
        let model = ScrollbackMapModel(terminal: terminal, debounce: .milliseconds(10), evictionCheckInterval: .milliseconds(25))
        defer { model.setVisible(false) }
        model.update(timeline: WorktreeTimeline(history: history, brief: nil))
        model.update(viewport: ScrollbackViewport(offset: 560, length: 40, total: terminal.rows.count))
        model.setVisible(true)
        await waitUntil { model.map?.marks.count == 2 }
        #expect(model.map?.row(for: activeInput.id.uuidString) == 580)

        // Move activeInput within the mutable active area and append a third message.
        terminal.rows[580] = "rewritten active row"
        terminal.rows[590] = "> keep going, this is not security related"
        terminal.rows.append(contentsOf: Array(repeating: "stream", count: 50))
        terminal.rows.append("> third message after active rewrite")
        let thirdInput = WorktreeHistory.UserInput(text: "third message after active rewrite", at: start.addingTimeInterval(1200))
        history.record(thirdInput)
        model.update(timeline: WorktreeTimeline(history: history, brief: nil))
        model.update(viewport: ScrollbackViewport(offset: terminal.rows.count - 40, length: 40, total: terminal.rows.count))
        await waitUntil { model.map?.marks.count == 3 }
        #expect(model.map?.row(for: firstInput.id.uuidString) == 40)
        #expect(model.map?.row(for: activeInput.id.uuidString) == 590)
        #expect(model.map?.row(for: thirdInput.id.uuidString) == 650)
        let activeSlice = try #require(terminal.readRanges.last)
        #expect(activeSlice.lowerBound == 552)

        // 2. Switching screens (screenGeneration bump) invalidates cache and forces a full rescan.
        screenGen += 1
        terminal.rows.swapAt(40, 45)
        await waitUntil { model.map?.row(for: firstInput.id.uuidString) == 45 }
        #expect(terminal.readRanges.last?.lowerBound == 0)

        // 3. Fallback backend (scrollbackState() == nil) still supports incremental appends
        // when firstRowText() and viewportLength remain unchanged.
        terminal.stateProvider = nil
        terminal.rows.swapAt(45, 46)
        model.terminalHistoryDidChange()
        await waitUntil { model.map?.row(for: firstInput.id.uuidString) == 46 }
        #expect(terminal.firstRowReads > 0)
        let readsBeforeFallbackAppend = terminal.reads
        terminal.rows.append(contentsOf: Array(repeating: "fallback output", count: 30))
        terminal.rows.append("> fourth fallback message")
        let fourthInput = WorktreeHistory.UserInput(text: "fourth fallback message", at: start.addingTimeInterval(1800))
        history.record(fourthInput)
        model.update(timeline: WorktreeTimeline(history: history, brief: nil))
        model.update(viewport: ScrollbackViewport(offset: terminal.rows.count - 40, length: 40, total: terminal.rows.count))
        await waitUntil { model.map?.row(for: fourthInput.id.uuidString) != nil }
        #expect(terminal.reads == readsBeforeFallbackAppend + 1)
        #expect((terminal.readRanges.last?.lowerBound ?? 0) > 500)
        #expect(model.map?.row(for: firstInput.id.uuidString) == 46)
        #expect(model.map?.row(for: fourthInput.id.uuidString) == terminal.rows.count - 1)
    }
}

@Suite("@spec CONTEXT-39: The scrollback map shall be one adjustable accessibility element labeled Scrollback map, whose value names the current message and its position, and whose increment and decrement move to the next newer or older message and scroll the terminal there.")
struct ScrollbackMapAccessibilityTests {
    @Test func adjustingStepsThroughMarks() {
        let map = ScrollbackMap(totalRows: 1000, marks: [
            .init(row: 10, kind: .input, eventID: "a"), .init(row: 20, kind: .peer, eventID: "b"),
            .init(row: 30, kind: .input, eventID: "c"),
        ])
        #expect(ScrollbackMapLayout.adjacentMark(in: map, from: nil, forward: false)?.eventID == "c")
        #expect(ScrollbackMapLayout.adjacentMark(in: map, from: "c", forward: false)?.eventID == "b")
        #expect(ScrollbackMapLayout.adjacentMark(in: map, from: "b", forward: true)?.eventID == "c")
        #expect(ScrollbackMapLayout.adjacentMark(in: map, from: "a", forward: false)?.eventID == "a", "Stops at the oldest")
        #expect(ScrollbackMapLayout.adjacentMark(in: map, from: "c", forward: true)?.eventID == "c", "Stops at the newest")
    }
}
#endif
