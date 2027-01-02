import CoreGraphics
import Foundation
import SwiftUI
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

#if os(macOS)
import AppKit
#elseif canImport(UIKit) && !targetEnvironment(macCatalyst)
import UIKit
#endif

@Suite("@spec AGENT-6.370: While Agent Chat contains human prompts, incoming peer notes, or agent responses, the application shall project them onto the shared scroll rail at their vertical transcript positions with orange rounded marks for human input, purple square-ended marks for incoming peer notes, and cyan square-ended marks for agent responses, outline the visible transcript region, omit collapsed work activity and hidden explanation rows, and hide the rail when no navigable messages are present.")
struct AgentChatScrollRailProjectionTests {
    private let binding = AgentChatBinding(agentID: "codex-1", assignmentID: "A", conversationID: "C")

    private func makeTranscript(_ items: [AgentChatItem]) -> AgentChatPresentation.Transcript {
        AgentChatPresentation.Transcript(AgentChatSnapshot(binding: binding, items: items), worktreePath: "/repo")
    }

    @Test func projectsUserPeerNotesAndAgentResponsesAndSkipsActivityNoticesAndHiddenWhyRows() throws {
        let items: [AgentChatItem] = [
            .init(id: "u1", turnID: "t1", kind: .user, text: """
                <graftty-peer-message agent="/work/reviewer#claude-abc">
                Check the retry backoff.
                </graftty-peer-message>
                Fix the retry loop.
                """, isComplete: true),
            .init(id: "r1", turnID: "t1", kind: .reasoning, text: "Inspecting backoff", isComplete: true),
            .init(id: "c1", turnID: "t1", kind: .command, text: "swift test", isComplete: true),
            .init(id: "a1", turnID: "t1", kind: .agent, text: "Updated the retry backoff and verified tests.", isComplete: true),
            .init(id: "n1", turnID: "t1", kind: .notice, text: "Compacted conversation", isComplete: true),
            .init(id: "why-u", turnID: "t2", kind: .user, text: AgentChatWhy.invocation(UUID()), isComplete: true),
            .init(id: "why-a", turnID: "t2", kind: .agent, text: "Hidden explanation reply", isComplete: true),
            .init(id: "u2", turnID: "t3", kind: .user, text: "[image]", isComplete: true),
            .init(id: "a2", turnID: "t3", kind: .agent, text: "   \n  ", isComplete: false),
        ]
        let presentation = makeTranscript(items)
        let messages = presentation.railMessages
        #expect(messages.count == 4)
        #expect(messages[0].id == "u1#0")
        #expect(messages[0].kind == .peer)
        #expect(messages[0].isIncomingPeer)
        #expect(messages[0].sender == "reviewer")
        #expect(messages[0].text == "Check the retry backoff.")

        #expect(messages[1].id == "u1#1")
        #expect(messages[1].kind == .input)
        #expect(!messages[1].isIncomingPeer)
        #expect(messages[1].text == "Fix the retry loop.")

        #expect(messages[2].id == "a1")
        #expect(messages[2].kind == .peer)
        #expect(!messages[2].isIncomingPeer)
        #expect(messages[2].sender == nil)
        #expect(messages[2].text == "Updated the retry backoff and verified tests.")

        #expect(messages[3].id == "u2")
        #expect(messages[3].kind == .input)
        #expect(messages[3].text == "Image")

        let metrics = AgentChatScrollRail.ScrollMetrics(
            contentHeight: 2400, topInset: 0, bottomInset: 0,
            visibleMinY: 1800, visibleMaxY: 2400, visibleHeight: 600, containerHeight: 600
        )
        let tops = ["u1#0": 16, "u1#1": 72, "a1": 420, "u2": 2100]
        let projection = try #require(AgentChatScrollRail.project(
            messages: messages, agentName: "Codex", rowTops: tops, metrics: metrics
        ))
        #expect(projection.map.totalRows == 2400)
        #expect(projection.map.marks.map(\.eventID) == ["u1#0", "u1#1", "a1", "u2"])
        #expect(projection.map.marks.map(\.row) == [16, 72, 420, 2100])
        #expect(projection.map.marks.map(\.kind) == [.peer, .input, .peer, .input])
        #expect(projection.entries["u1#0"]?.isIncomingPeer == true)
        #expect(projection.entries["u1#0"]?.speaker == "reviewer")
        #expect(projection.entries["a1"]?.isIncomingPeer == false)
        #expect(projection.entries["a1"]?.speaker == "Codex")
        #expect(projection.viewport == ScrollbackViewport(offset: 1800, length: 600, total: 2400))

        // Empty agentName falls back to Peer agent instead of blank speaker, and .zero metrics hide until measured.
        let fallbackProjection = try #require(AgentChatScrollRail.project(
            messages: messages, agentName: "", rowTops: tops, metrics: metrics
        ))
        #expect(fallbackProjection.entries["a1"]?.speaker == "Peer agent")
        #expect(AgentChatScrollRail.project(messages: messages, agentName: "Codex", rowTops: tops, metrics: .zero) == nil)

        // Non-zero topInset keeps mark rows in content coordinates so scrollTo(y:) lands below the bar.
        let insetMetrics = AgentChatScrollRail.ScrollMetrics(
            contentHeight: 2000, topInset: 54, bottomInset: 0,
            visibleMinY: -54, visibleMaxY: 546, visibleHeight: 600, containerHeight: 600
        )
        let insetProjection = try #require(AgentChatScrollRail.project(
            messages: messages, agentName: "Codex", rowTops: tops, metrics: insetMetrics
        ))
        #expect(insetProjection.map.row(for: "u1#0") == 16)
        #expect(insetProjection.viewport.offset == 0)
        #expect(AgentChatScrollRail.scrollCommand(forRow: 16, metrics: insetMetrics).targetY == 16)
    }

    @Test func incrementalTranscriptUpdatesKeepRailMessagesInSync() throws {
        var transcript = AgentChatTranscript(snapshot: AgentChatSnapshot(binding: binding))
        var presentation = AgentChatPresentation.Transcript(transcript.snapshot, worktreePath: "/repo")
        let events: [AgentChatEvent] = [
            .item(.init(id: "u1", turnID: "t1", kind: .user, text: "First prompt", isComplete: true)),
            .turnState(.active),
            .textDelta(itemID: "a1", turnID: "t1", kind: .agent, delta: "   "),
            .textDelta(itemID: "a1", turnID: "t1", kind: .agent, delta: "Working"),
            .textDelta(itemID: "a1", turnID: "t1", kind: .agent, delta: " now."),
            .turnState(.idle),
        ]
        for (index, event) in events.enumerated() {
            let update = AgentChatUpdate(sequence: index + 1, event: event)
            transcript.apply(update)
            presentation = try #require(presentation.updating(update, snapshot: transcript.snapshot))
            let rebuilt = AgentChatPresentation.Transcript(transcript.snapshot, worktreePath: "/repo")
            #expect(presentation.railMessages == rebuilt.railMessages)
        }
        #expect(presentation.railMessages.map(\.id) == ["u1", "a1"])
        #expect(presentation.railMessages.last?.text == "Working now.")
    }

    @Test func hidesWhenConversationHasNoNavigableMessages() {
        let items: [AgentChatItem] = [
            .init(id: "r1", turnID: "t1", kind: .reasoning, text: "Working", isComplete: true),
            .init(id: "n1", turnID: "t1", kind: .notice, text: "Session started", isComplete: true),
        ]
        let presentation = makeTranscript(items)
        let messages = presentation.railMessages
        #expect(messages.isEmpty)
        let metrics = AgentChatScrollRail.ScrollMetrics(
            contentHeight: 200, topInset: 0, bottomInset: 0,
            visibleMinY: 0, visibleMaxY: 200, visibleHeight: 600, containerHeight: 600
        )
        #expect(AgentChatScrollRail.project(messages: messages, agentName: "Codex", rowTops: [:], metrics: metrics) == nil)
    }

    @Test func shortConversationUsesViewportHeightSoMarksMatchVisiblePositionsAndViewportCoversFullStrip() throws {
        let items: [AgentChatItem] = [
            .init(id: "u1", turnID: "t1", kind: .user, text: "Hi", isComplete: true),
            .init(id: "a1", turnID: "t1", kind: .agent, text: "Hello!", isComplete: true),
        ]
        let presentation = makeTranscript(items)
        let messages = presentation.railMessages
        let metrics = AgentChatScrollRail.ScrollMetrics(
            contentHeight: 180, topInset: 0, bottomInset: 0,
            visibleMinY: 0, visibleMaxY: 600, visibleHeight: 600, containerHeight: 600
        )
        let projection = try #require(AgentChatScrollRail.project(
            messages: messages, agentName: "Claude", rowTops: ["u1": 16, "a1": 88], metrics: metrics
        ))
        #expect(projection.map.totalRows == 600)
        #expect(projection.viewport == ScrollbackViewport(offset: 0, length: 600, total: 600))
        let layout = ScrollbackMapLayout(height: 300, map: projection.map, viewport: projection.viewport)
        let box = layout.viewportBox(projection.viewport)
        #expect(box.y == 0 && box.height == 300)
    }
}

@Suite("@spec AGENT-6.371: When the user clicks the Agent Chat scroll rail on Mac, scrubs it, or steps along it with the scroll wheel, the application shall jump to clicked marks, center scrubbed positions, clamp non-scrollable short conversations without unpinning, unpin follow-latest when moving away from the bottom even during streaming, and re-pin follow-latest when returning to the bottom.")
struct AgentChatScrollRailNavigationTests {
    @Test func shortConversationClampsToTopAndStaysPinned() {
        let shortMetrics = AgentChatScrollRail.ScrollMetrics(
            contentHeight: 220, topInset: 0, bottomInset: 0,
            visibleMinY: 0, visibleMaxY: 600, visibleHeight: 600, containerHeight: 600
        )
        let command = AgentChatScrollRail.scrollCommand(forRow: 150, metrics: shortMetrics)
        #expect(!command.scrollable)
        #expect(command.targetY == 0)
        #expect(command.pinsToBottom)

        var state = AgentChatScrollState()
        state.didRequestRailScroll(distanceFromBottom: command.distanceFromBottom, scrollable: command.scrollable)
        #expect(state.isPinnedToBottom)
        #expect(!state.isScrolledUp)
    }

    @Test func longConversationUnpinsDuringStreamingIgnoresStaleBottomFrameAndRepinsAtBottom() {
        let longMetrics = AgentChatScrollRail.ScrollMetrics(
            contentHeight: 4000, topInset: 0, bottomInset: 0,
            visibleMinY: 3400, visibleMaxY: 4000, visibleHeight: 600, containerHeight: 600
        )
        var state = AgentChatScrollState()
        state.updateGeometry(contentHeight: 4000, bottomInset: 0, visibleMaxY: 4000, containerHeight: 600)
        #expect(state.isPinnedToBottom)

        // Click an older mark near the top while content is actively streaming.
        let jumpUp = AgentChatScrollRail.scrollCommand(forRow: 420, metrics: longMetrics)
        #expect(jumpUp.scrollable)
        #expect(jumpUp.targetY == 420)
        #expect(!jumpUp.pinsToBottom)
        state.didRequestRailScroll(distanceFromBottom: jumpUp.distanceFromBottom, scrollable: jumpUp.scrollable)
        #expect(!state.isPinnedToBottom)
        #expect(state.isScrolledUp)

        // Stale streaming frames at the old bottom (even with growing visibleMaxY or idle phase) must not re-pin.
        state.updateGeometry(contentHeight: 4020, bottomInset: 0, visibleMaxY: 4020, containerHeight: 600)
        state.scrollPhaseChanged(interacting: false)
        #expect(!state.isPinnedToBottom)

        // Once the scroll view lands at the jumped offset, further streaming stays unpinned.
        state.updateGeometry(contentHeight: 4020, bottomInset: 0, visibleMaxY: 1020, containerHeight: 600)
        #expect(!state.isPinnedToBottom)
        #expect(state.isScrolledUp)
        state.updateGeometry(contentHeight: 4300, bottomInset: 0, visibleMaxY: 1020, containerHeight: 600)
        #expect(!state.isPinnedToBottom)

        // Content shrinking onto the bottom clears pendingUnpinnedScroll and re-pins.
        var shrinkState = AgentChatScrollState()
        shrinkState.updateGeometry(contentHeight: 2000, bottomInset: 0, visibleMaxY: 2000, containerHeight: 600)
        shrinkState.didRequestRailScroll(distanceFromBottom: 60, scrollable: true)
        #expect(!shrinkState.isPinnedToBottom)
        shrinkState.updateGeometry(contentHeight: 1940, bottomInset: 0, visibleMaxY: 1940, containerHeight: 600)
        #expect(shrinkState.isPinnedToBottom)

        // Scrubbing down to the bottom clamps to maxScrollOffset and re-pins follow-latest.
        let grownMetrics = AgentChatScrollRail.ScrollMetrics(
            contentHeight: 4300, topInset: 0, bottomInset: 0,
            visibleMinY: 420, visibleMaxY: 1020, visibleHeight: 600, containerHeight: 600
        )
        let scrubBottom = AgentChatScrollRail.scrollCommand(forRow: 4200, metrics: grownMetrics)
        #expect(scrubBottom.targetY == 3700)
        #expect(scrubBottom.pinsToBottom)
        state.didRequestRailScroll(distanceFromBottom: scrubBottom.distanceFromBottom, scrollable: scrubBottom.scrollable)
        #expect(state.isPinnedToBottom)
        #expect(!state.isScrolledUp)

        // Returning via normal scroll also re-pins after an earlier rail jump.
        let jumpMid = AgentChatScrollRail.scrollCommand(forRow: 1500, metrics: grownMetrics)
        state.didRequestRailScroll(distanceFromBottom: jumpMid.distanceFromBottom, scrollable: jumpMid.scrollable)
        state.updateGeometry(contentHeight: 4300, bottomInset: 0, visibleMaxY: 2100, containerHeight: 600)
        #expect(!state.isPinnedToBottom)
        state.scrollPhaseChanged(interacting: true)
        state.updateGeometry(contentHeight: 4300, bottomInset: 0, visibleMaxY: 4290, containerHeight: 600)
        state.scrollPhaseChanged(interacting: false)
        #expect(state.isPinnedToBottom)
        #expect(!state.isScrolledUp)
    }
}

/// The scroll view settles after a resize with an upward move that no reader made (AGENT-6.425).
struct AgentChatScrollSettlingTests {
    private func shrunk() -> AgentChatScrollState {
        var state = AgentChatScrollState()
        state.updateGeometry(contentHeight: 798, bottomInset: 0, visibleMaxY: 798, containerHeight: 738)
        state.updateGeometry(contentHeight: 757, bottomInset: 0, visibleMaxY: 757, containerHeight: 647)
        return state
    }

    @Test func settlingAfterAShrinkKeepsFollowing() {
        var state = shrunk()
        state.updateGeometry(contentHeight: 757, bottomInset: 0, visibleMaxY: 666, containerHeight: 647)
        #expect(state.isPinnedToBottom)
        // The question and the banner follow, and the scroll view moves further than either shrink.
        state.updateGeometry(contentHeight: 757, bottomInset: 0, visibleMaxY: 575, containerHeight: 647)
        state.updateGeometry(contentHeight: 757, bottomInset: 0, visibleMaxY: 418, containerHeight: 490)
        state.updateGeometry(contentHeight: 757, bottomInset: 0, visibleMaxY: 300, containerHeight: 490)
        #expect(state.isPinnedToBottom)
        #expect(state.containerChanges == 2)
        // The end of the wait returns to the latest message once.
        let returnsToLatest = state.layoutSettled(), repeats = state.layoutSettled()
        #expect(returnsToLatest)
        #expect(!repeats)
    }

    /// SwiftUI ignores a repeated position, so Chat stayed where a resize had left it.
    @Test func requestsForTheLatestMessageNeverRepeatAPosition() {
        var state = AgentChatScrollState()
        let offsets = (0..<8).map { _ in state.nextBottomOffset(maxScrollOffset: 6000) }
        #expect(Set(offsets).count == 8)
        #expect(offsets.allSatisfy { $0 <= 6000 && $0 > 5999.5 })
        #expect(state.nextBottomOffset(maxScrollOffset: 0) == 0)
    }

    @Test func aReaderStillUnpins() {
        var later = shrunk()
        let wasLeftBehind = later.layoutSettled()
        #expect(!wasLeftBehind)
        later.updateGeometry(contentHeight: 757, bottomInset: 0, visibleMaxY: 666, containerHeight: 647)
        #expect(!later.isPinnedToBottom)

        var dragging = shrunk()
        dragging.scrollPhaseChanged(interacting: true)
        dragging.updateGeometry(contentHeight: 757, bottomInset: 0, visibleMaxY: 666, containerHeight: 647)
        #expect(!dragging.isPinnedToBottom)
    }
}

#if os(macOS)
@MainActor
@Suite("@spec AGENT-6.372: While Agent Chat shows the scroll rail on Mac, the application shall place it in a fixed trailing gutter beside the transcript so clicks, drags, wheel events, and text selection outside the rail and preview cards continue to reach the transcript, while rail hover, wheel stepping, preview card clicks, and scrubbing navigate chat history.")
struct AgentChatMacScrollRailTests {
    private static func longSnapshot(turns: Int) -> AgentChatSnapshot {
        let binding = AgentChatBinding(agentID: "codex-1", assignmentID: "A", conversationID: "C")
        var items: [AgentChatItem] = []
        for turn in 1...turns {
            items.append(.init(
                id: "u-\(turn)", turnID: "t-\(turn)", kind: .user,
                text: "User request number \(turn) with enough detail to stay distinct in the rail preview.",
                isComplete: true
            ))
            items.append(.init(
                id: "a-\(turn)", turnID: "t-\(turn)", kind: .agent,
                text: String(repeating: "Detailed agent response for turn \(turn) explaining the layout and scroll behavior. ", count: 6),
                isComplete: true
            ))
        }
        return AgentChatSnapshot(binding: binding, items: items)
    }

    private func descendants(_ view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }

    private func waitUntil(_ host: NSView, _ condition: () -> Bool) async {
        for _ in 0..<150 {
            host.layoutSubtreeIfNeeded()
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
        host.layoutSubtreeIfNeeded()
    }

    @Test func macChatPlacesRailInTrailingGutterPreservesTranscriptInputAndNavigatesLongHistory() async throws {
        _ = NSApplication.shared
        let model = AgentChatModel(retryDelays: [])
        let (updates, continuation) = AsyncStream<AgentChatUpdate>.makeStream()
        let snapshot = Self.longSnapshot(turns: 20)
        let connection = AgentChatConnection(
            open: { .attached(snapshot, updates) },
            submit: { _ in .accepted },
            answer: { _, _, _ in true }
        )
        let view = AgentChatView(
            model: model, tabID: "rail-long", agentName: "Codex",
            connection: connection, theme: .fallback, showTerminal: { _ in }
        )
        .environment(\.accessibilityEnabled, true)
        .frame(width: 640, height: 520)

        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 640, height: 520),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.orderFront(nil)
        defer { continuation.finish(); window.contentView = nil; window.close() }

        await waitUntil(host) {
            self.descendants(host).contains { $0 is ScrollbackMapPointerView }
        }
        let pointer = try #require(descendants(host).compactMap { $0 as? ScrollbackMapPointerView }.first)
        let scrollViews = descendants(host).compactMap { $0 as? NSScrollView }
        let transcript = try #require(scrollViews.max { $0.bounds.height < $1.bounds.height })
        await waitUntil(host) {
            transcript.documentVisibleRect.minY > 200
        }
        let railFrame = pointer.convert(pointer.bounds, to: host)
        let transcriptFrame = transcript.convert(transcript.bounds, to: host)

        #expect(abs(railFrame.width - ScrollbackMapLayout.macGutterWidth) <= 0.5)
        #expect(abs(railFrame.minX - transcriptFrame.maxX) <= 1.0, "Rail sits in a fixed trailing gutter beside the transcript")

        // Transcript area outside the gutter stays hit-testable for scrolling and text selection.
        let midTranscript = transcript.convert(NSPoint(x: transcript.bounds.midX, y: transcript.bounds.midY), to: host.superview)
        let transcriptHit = host.hitTest(midTranscript)
        #expect(transcriptHit != nil && transcriptHit !== pointer && !transcriptHit!.isDescendant(of: pointer))

        // Hovering the rail reveals preview cards without shifting the gutter.
        let topRailPoint = pointer.convert(NSPoint(x: 7, y: ScrollbackMapLayout.stripInset.top + 8), to: nil)
        let moveEvent = try #require(NSEvent.mouseEvent(
            with: .mouseMoved, location: topRailPoint, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 0, pressure: 0
        ))
        pointer.mouseMoved(with: moveEvent)
        await waitUntil(host) { pointer.previewArea != nil }
        #expect(pointer.previewArea != nil)

        if let dir = ProcessInfo.processInfo.environment["GRAFTTY_CHAT_RAIL_SCREENSHOT_DIR"] {
            try await Task.sleep(for: .milliseconds(250))
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let url = URL(fileURLWithPath: dir, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try #require(bitmap.representation(using: .png, properties: [:]))
                .write(to: url.appendingPathComponent("mac-chat-scroll-rail.png"))
        }

        // Clicking near the top of the rail jumps up into history and unpins from bottom.
        let initialOffset = transcript.documentVisibleRect.minY
        #expect(initialOffset > 200)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: topRailPoint, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
            ))
            window.sendEvent(event)
        }
        await waitUntil(host) {
            transcript.documentVisibleRect.minY < initialOffset - 200
        }
        let jumpedOffset = transcript.documentVisibleRect.minY
        #expect(jumpedOffset < initialOffset - 200, "Clicking top of rail should scroll chat up into history")

        // Appending a new message while scrolled up must preserve reading position (no yank to bottom).
        let docHeightBeforeAppend = transcript.documentView?.bounds.height ?? 0
        continuation.yield(.init(sequence: 1, event: .item(.init(
            id: "a-21", turnID: "t-21", kind: .agent,
            text: "New message arriving while the user reads earlier history.",
            isComplete: true
        ))))
        await waitUntil(host) {
            model.snapshot?.items.last?.id == "a-21"
                && (transcript.documentView?.bounds.height ?? 0) > docHeightBeforeAppend + 10
        }
        #expect(abs(transcript.documentVisibleRect.minY - jumpedOffset) < 40,
                "Appending a new message while scrolled up via rail must not yank back to bottom")

        // Clicking near the bottom of the rail returns to the bottom and re-pins follow-latest.
        let bottomRailPoint = pointer.convert(NSPoint(x: 7, y: pointer.bounds.height - ScrollbackMapLayout.stripInset.bottom - 2), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: bottomRailPoint, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
            ))
            window.sendEvent(event)
        }
        await waitUntil(host) {
            transcript.documentVisibleRect.minY > jumpedOffset + 200
        }
        let returnedOffset = transcript.documentVisibleRect.minY
        #expect(returnedOffset > jumpedOffset + 200)

        // New messages arriving after returning to the bottom should advance to stay at the bottom.
        continuation.yield(.init(sequence: 2, event: .item(.init(
            id: "a-22", turnID: "t-22", kind: .agent,
            text: String(repeating: "Follow-latest confirmation after returning to the bottom. ", count: 8),
            isComplete: true
        ))))
        await waitUntil(host) {
            transcript.documentVisibleRect.minY > returnedOffset + 20
        }
        #expect(transcript.documentVisibleRect.minY > returnedOffset + 20)

        // Drag scrubbing moves smoothly through history and preserves rail placement.
        let midRailY = pointer.bounds.height * 0.5
        for (type, y) in [(NSEvent.EventType.leftMouseDown, pointer.bounds.height - 12),
                          (.leftMouseDragged, midRailY),
                          (.leftMouseUp, midRailY)] {
            let location = pointer.convert(NSPoint(x: 7, y: y), to: nil)
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
            ))
            window.sendEvent(event)
        }
        await waitUntil(host) {
            transcript.documentVisibleRect.minY > jumpedOffset + 200
                && transcript.documentVisibleRect.minY < returnedOffset - 200
        }
        let scrubbedOffset = transcript.documentVisibleRect.minY
        #expect(scrubbedOffset > jumpedOffset + 200)
        #expect(scrubbedOffset < returnedOffset - 200)

        // Wheel over the rail steps the focused message without scrolling the chat transcript,
        // and clicking afterwards jumps to the stepped message.
        let wheelBefore = transcript.documentVisibleRect.minY
        let wheelLocation = pointer.convert(NSPoint(x: 7, y: midRailY), to: nil)
        for _ in 0..<4 {
            pointer.scrollWheel(with: ChatRailWheelEvent(point: wheelLocation))
        }
        try await Task.sleep(for: .milliseconds(80))
        host.layoutSubtreeIfNeeded()
        #expect(abs(transcript.documentVisibleRect.minY - wheelBefore) < 2,
                "Wheel over the rail must step focus without scrolling the chat transcript")
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: wheelLocation, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
            ))
            window.sendEvent(event)
        }
        await waitUntil(host) {
            transcript.documentVisibleRect.minY > wheelBefore + 80
        }
        #expect(transcript.documentVisibleRect.minY > wheelBefore + 80,
                "Clicking after wheel-stepping should jump to the wheel-focused message")
    }

    @Test func shortConversationShowsRailWithoutUnpinningWhenHistoryGrows() async throws {
        _ = NSApplication.shared
        let model = AgentChatModel(retryDelays: [])
        let (updates, continuation) = AsyncStream<AgentChatUpdate>.makeStream()
        let snapshot = Self.longSnapshot(turns: 1)
        let connection = AgentChatConnection(
            open: { .attached(snapshot, updates) },
            submit: { _ in .accepted },
            answer: { _, _, _ in true }
        )
        let view = AgentChatView(
            model: model, tabID: "rail-short", agentName: "Codex",
            connection: connection, theme: .fallback, showTerminal: { _ in }
        )
        .frame(width: 600, height: 520)

        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 600, height: 520),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { continuation.finish(); window.contentView = nil; window.close() }

        await waitUntil(host) {
            self.descendants(host).contains { $0 is ScrollbackMapPointerView }
        }
        let pointer = try #require(descendants(host).compactMap { $0 as? ScrollbackMapPointerView }.first)
        let transcript = try #require(descendants(host).compactMap { $0 as? NSScrollView }.max { $0.bounds.height < $1.bounds.height })
        let clickPoint = pointer.convert(NSPoint(x: 7, y: ScrollbackMapLayout.stripInset.top + 8), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: clickPoint, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
            ))
            window.sendEvent(event)
        }
        try await Task.sleep(for: .milliseconds(80))
        host.layoutSubtreeIfNeeded()
        #expect(transcript.documentVisibleRect.minY <= 1)

        // Grow the short conversation past the viewport height; follow-latest should still track the bottom.
        var seq = 1
        for turn in 2...12 {
            continuation.yield(.init(sequence: seq, event: .item(.init(
                id: "u-\(turn)", turnID: "t-\(turn)", kind: .user,
                text: "Follow-up prompt \(turn)", isComplete: true
            ))))
            seq += 1
            continuation.yield(.init(sequence: seq, event: .item(.init(
                id: "a-\(turn)", turnID: "t-\(turn)", kind: .agent,
                text: String(repeating: "Long reply \(turn) that overflows the short viewport. ", count: 6),
                isComplete: true
            ))))
            seq += 1
        }
        await waitUntil(host) {
            let docHeight = transcript.documentView?.bounds.height ?? 0
            return docHeight > transcript.contentView.bounds.height + 200
                && transcript.documentVisibleRect.maxY >= docHeight - 60
        }
        let docHeight = try #require(transcript.documentView?.bounds.height)
        #expect(transcript.documentVisibleRect.maxY >= docHeight - 60,
                "Short conversation should remain pinned to bottom as it grows past the viewport")
    }

    @Test func emptyChatHidesScrollRail() async throws {
        _ = NSApplication.shared
        let model = AgentChatModel(retryDelays: [])
        let (updates, continuation) = AsyncStream<AgentChatUpdate>.makeStream()
        let snapshot = AgentChatSnapshot(binding: .init(agentID: "codex-1", assignmentID: "A", conversationID: "C"))
        let connection = AgentChatConnection(
            open: { .attached(snapshot, updates) },
            submit: { _ in .accepted },
            answer: { _, _, _ in true }
        )
        let view = AgentChatView(
            model: model, tabID: "rail-empty", agentName: "Codex",
            connection: connection, theme: .fallback, showTerminal: { _ in }
        )
        .frame(width: 500, height: 420)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 500, height: 420),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { continuation.finish(); window.contentView = nil; window.close() }
        await waitUntil(host) { model.snapshot != nil }
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        #expect(model.snapshot != nil)
        #expect(descendants(host).compactMap { $0 as? ScrollbackMapPointerView }.isEmpty)
    }
}

@MainActor
private final class ChatRailWheelEvent: NSEvent {
    let point: NSPoint
    init(point: NSPoint) { self.point = point; super.init() }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var locationInWindow: NSPoint { point }
    override var type: NSEvent.EventType { .scrollWheel }
    override var scrollingDeltaY: CGFloat { -1 }
    override var hasPreciseScrollingDeltas: Bool { false }
    override var momentumPhase: NSEvent.Phase { [] }
}
#endif

#if canImport(UIKit) && !targetEnvironment(macCatalyst)
@MainActor
struct AgentChatMobileScrollRailUITests {
    private static func longSnapshot(turns: Int) -> AgentChatSnapshot {
        let binding = AgentChatBinding(agentID: "codex-1", assignmentID: "A", conversationID: "C")
        var items: [AgentChatItem] = []
        for turn in 1...turns {
            items.append(.init(
                id: "u-\(turn)", turnID: "t-\(turn)", kind: .user,
                text: "Mobile prompt number \(turn) for scroll rail verification.",
                isComplete: true
            ))
            items.append(.init(
                id: "a-\(turn)", turnID: "t-\(turn)", kind: .agent,
                text: String(repeating: "Mobile response line for turn \(turn). ", count: 6),
                isComplete: true
            ))
        }
        return AgentChatSnapshot(binding: binding, items: items)
    }

    private func descendants(of root: UIView) -> [UIView] {
        [root] + root.subviews.flatMap { descendants(of: $0) }
    }

    private func accessibilityObjects(in root: NSObject) -> [NSObject] {
        var result: [NSObject] = []
        var pending = [root]
        var seen: Set<ObjectIdentifier> = []
        while let object = pending.popLast(), result.count < 4096 {
            guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
            result.append(object)
            if let view = object as? UIView { pending.append(contentsOf: view.subviews) }
            pending.append(contentsOf: (object.accessibilityElements ?? []).compactMap { $0 as? NSObject })
            pending.append(contentsOf: (object.automationElements ?? []).compactMap { $0 as? NSObject })
            for index in 0..<max(0, min(object.accessibilityElementCount(), 128)) {
                if let child = object.accessibilityElement(at: index) as? NSObject { pending.append(child) }
            }
        }
        return result
    }

    @Test func iosChatMountsScrollRailAtTrailingEdgeInsideWindow() async throws {
        let model = AgentChatModel(retryDelays: [])
        let (updates, continuation) = AsyncStream<AgentChatUpdate>.makeStream()
        let snapshot = Self.longSnapshot(turns: 20)
        let connection = AgentChatConnection(
            open: { .attached(snapshot, updates) },
            submit: { _ in .accepted },
            answer: { _, _, _ in true }
        )
        let root = AgentChatView(
            model: model, tabID: "ios-rail", agentName: "Codex",
            connection: connection, theme: .fallback, showTerminal: { _ in }
        )
        .frame(width: 390, height: 620)
        .environment(\.scenePhase, .active)
        .environment(\.accessibilityEnabled, true)

        let host = UIHostingController(rootView: root)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 620)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            continuation.finish()
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }

        func findRail() -> NSObject? {
            host.view.layoutIfNeeded()
            return accessibilityObjects(in: host.view).first {
                ($0 as? UIAccessibilityIdentification)?.accessibilityIdentifier == AgentChatScrollRail.accessibilityIdentifier
                    || $0.accessibilityLabel == "Scrollback map"
            }
        }

        for _ in 0..<120 {
            if model.snapshot != nil, let rail = findRail(), rail.accessibilityFrame.height > 100 {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let rail = try #require(findRail())
        let railFrame = host.view.convert(rail.accessibilityFrame, from: window.screen.coordinateSpace)
        #expect(abs(railFrame.width - ScrollbackMapLayout.mobileTouchWidth) <= 1.5)
        #expect(abs(railFrame.maxX - host.view.bounds.maxX) <= 1.5)
        #expect(railFrame.height > 150)
        #expect(rail.accessibilityValue?.contains("of 40") == true)

        let scrollView = try #require(descendants(of: host.view).compactMap { $0 as? UIScrollView }.max { $0.bounds.height < $1.bounds.height })
        #expect(scrollView.contentSize.height > scrollView.bounds.height)

        // Wait for initial bottom anchor to settle, then step far up into history via the rail.
        for _ in 0..<40 where scrollView.contentOffset.y < scrollView.contentSize.height - scrollView.bounds.height - 80 {
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        if let dir = ProcessInfo.processInfo.environment["GRAFTTY_CHAT_RAIL_SCREENSHOT_DIR"] {
            host.view.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            let url = URL(fileURLWithPath: dir, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try #require(image.pngData()).write(to: url.appendingPathComponent("ios-chat-scroll-rail.png"))
        }
        let initialOffset = scrollView.contentOffset.y
        #expect(initialOffset > 400)
        for _ in 0..<25 {
            findRail()?.accessibilityDecrement()
            try await Task.sleep(for: .milliseconds(15))
        }
        for _ in 0..<80 {
            host.view.layoutIfNeeded()
            if scrollView.contentOffset.y < initialOffset - 400 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let scrolledUpOffset = scrollView.contentOffset.y
        #expect(scrolledUpOffset < initialOffset - 400, "Rail navigation on iOS should scroll chat up into history")

        // Appending a new message while scrolled up must not yank back to the bottom.
        let contentHeightBefore = scrollView.contentSize.height
        continuation.yield(.init(sequence: 1, event: .item(.init(
            id: "a-21", turnID: "t-21", kind: .agent,
            text: "New mobile reply while reading earlier history.", isComplete: true
        ))))
        for _ in 0..<80 {
            host.view.layoutIfNeeded()
            if model.snapshot?.items.last?.id == "a-21", scrollView.contentSize.height > contentHeightBefore + 10 {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(model.snapshot?.items.last?.id == "a-21")
        #expect(abs(scrollView.contentOffset.y - scrolledUpOffset) < 40)

        // Stepping forward back to the newest message returns to the bottom and resumes follow-latest.
        for _ in 0..<26 {
            findRail()?.accessibilityIncrement()
            try await Task.sleep(for: .milliseconds(15))
        }
        for _ in 0..<80 {
            host.view.layoutIfNeeded()
            if scrollView.contentOffset.y > scrolledUpOffset + 400 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let returnedOffset = scrollView.contentOffset.y
        #expect(returnedOffset > scrolledUpOffset + 400)

        continuation.yield(.init(sequence: 2, event: .item(.init(
            id: "a-22", turnID: "t-22", kind: .agent,
            text: String(repeating: "Mobile follow-latest verification after returning to bottom. ", count: 6),
            isComplete: true
        ))))
        for _ in 0..<80 {
            host.view.layoutIfNeeded()
            if scrollView.contentOffset.y > returnedOffset + 20 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(scrollView.contentOffset.y > returnedOffset + 20)
    }
}
#endif
