import CoreGraphics
import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

@Suite("@spec CONTEXT-93: While an agent card shows its conversation map, the application shall draw each located message as miniature lines of text at its place in the scrollback, with more lines for a longer message up to what fits before the next one, leave a message that starts within a line of the one above it to that block, and draw the same lines every time.")
struct ConversationMapLayoutTests {
    private let size = CGSize(width: 220, height: 300)

    private func entry(_ kind: ScrollbackMap.Kind, _ length: Int, at time: Double? = nil, incoming: Bool = false) -> ScrollbackMapEntry {
        ScrollbackMapEntry(kind: kind, text: String(repeating: "a", count: length), timestamp: time, sender: nil, isIncomingPeer: incoming)
    }

    @Test func aLongerMessageGetsMoreLinesAndKindsFollowTheirSource() {
        let map = ScrollbackMap(totalRows: 1000, marks: [
            .init(row: 100, kind: .input, eventID: "you"), .init(row: 500, kind: .peer, eventID: "reply"),
            .init(row: 900, kind: .peer, eventID: "agent"),
        ])
        let entries = ["you": entry(.input, 20), "reply": entry(.peer, 600), "agent": entry(.peer, 130, incoming: true)]
        let blocks = ConversationMapLayout.blocks(map: map, entries: entries, size: size)
        #expect(blocks.map(\.id) == ["you", "reply", "agent"])
        #expect(blocks.map(\.kind) == [.input, .reply, .incoming])
        #expect(blocks.map(\.lines.count) == [1, 10, 3])
        #expect(blocks.map(\.row) == [100, 500, 900])
        let reply = blocks[1].lines
        #expect(reply.dropLast().allSatisfy { $0.width >= 140 } && reply.last!.width < 130)
        #expect(zip(reply, reply.dropFirst()).allSatisfy { $1.minY - $0.minY == ConversationMapLayout.linePitch })
        #expect(blocks == ConversationMapLayout.blocks(map: map, entries: entries, size: size))
    }

    @Test func linesStopAtTheNextMessageAndCrowdedMessagesShareABlock() {
        let map = ScrollbackMap(totalRows: 1000, marks: [
            .init(row: 990, kind: .peer, eventID: "long"), .init(row: 991, kind: .input, eventID: "crowded"),
            .init(row: 996, kind: .input, eventID: "next"),
        ])
        let entries = ["long": entry(.peer, 600), "crowded": entry(.input, 10), "next": entry(.input, 10)]
        let blocks = ConversationMapLayout.blocks(map: map, entries: entries, size: size)
        #expect(blocks.map(\.id) == ["long", "next"])
        #expect(blocks[0].lines.last!.maxY <= blocks[1].lines[0].minY)
    }

    @Test func nothingIsDrawnWithoutAMap() {
        #expect(ConversationMapLayout.blocks(map: nil, entries: [:], size: size).isEmpty)
        #expect(ConversationMapLayout.viewportBand(map: nil, viewport: .empty, size: size) == nil)
    }
}

@Suite("@spec CONTEXT-94: While an agent's conversation map is shown, the application shall draw each pull request landmark recorded after the agent's first timed message as one line across the map, placed between the messages before and after it in proportion to the time elapsed, mark a failed check result on it, and prefer it over the message it crosses under the pointer.")
struct ConversationMapForgeTests {
    private func event(at time: Double, checks: String? = nil) -> ForgeEvent {
        ForgeEvent(id: UUID(), kind: .pushed, timestamp: time, number: 905, title: "Stage", commit: "abcdef123", checks: checks)
    }

    @Test func aLandmarkSitsBetweenItsNeighboursInTime() {
        let marks = [(row: 100, timestamp: 1_000.0), (row: 300, timestamp: 2_000.0)]
        #expect(ConversationMapLayout.forgeRow(for: event(at: 1_250), marks: marks) == 150)
        #expect(ConversationMapLayout.forgeRow(for: event(at: 5_000), marks: marks) == 300)
        #expect(ConversationMapLayout.forgeRow(for: event(at: 500), marks: marks) == nil)
    }

    @Test func aLandmarkIsOneLineAndWinsThePointer() throws {
        let map = ScrollbackMap(totalRows: 1000, marks: [.init(row: 900, kind: .peer, eventID: "reply"), .init(row: 990, kind: .input, eventID: "you")])
        let entries = ["reply": ScrollbackMapEntry(kind: .peer, text: String(repeating: "a", count: 600), timestamp: 1_000, sender: nil),
                       "you": ScrollbackMapEntry(kind: .input, text: "next", timestamp: 2_000, sender: nil)]
        let early = event(at: 10), push = event(at: 1_100, checks: "failure")
        let blocks = ConversationMapLayout.blocks(map: map, entries: entries, forge: [early, push], size: CGSize(width: 220, height: 300))
        let line = try #require(blocks.first { $0.id == push.id.uuidString })
        #expect(line.kind == .forge(failed: true) && line.lines.count == 1 && line.lines[0].width == 220)
        #expect(!blocks.contains { $0.id == early.id.uuidString })
        #expect(ConversationMapLayout.block(at: CGPoint(x: 50, y: line.lines[0].midY), in: blocks)?.id == push.id.uuidString)
    }

    @Test("@spec CONTEXT-100: When a user clicks a pull request landmark on the card of an agent, the application shall find the message before the landmark in the staged terminal and scroll the same number of rows past it, so the jump still lands after staging mounts or resizes the terminal.")
    func aLandmarkJumpIsAnchoredToTheMessageBeforeIt() throws {
        let map = ScrollbackMap(totalRows: 1000, marks: [.init(row: 900, kind: .peer, eventID: "reply"), .init(row: 990, kind: .input, eventID: "you")])
        let entries = ["reply": ScrollbackMapEntry(kind: .peer, text: "done", timestamp: 1_000, sender: nil),
                       "you": ScrollbackMapEntry(kind: .input, text: "next", timestamp: 2_000, sender: nil)]
        let push = event(at: 1_500)
        let blocks = ConversationMapLayout.blocks(map: map, entries: entries, forge: [push], size: CGSize(width: 220, height: 300))
        let line = try #require(blocks.first { $0.id == push.id.uuidString })
        #expect(line.row == 945)
        #expect(line.anchor == .init(eventID: "reply", offset: 45))
        #expect(blocks.first { $0.id == "you" }?.anchor == .init(eventID: "you", offset: 0))
    }
}

@Suite("@spec CONTEXT-95: While the rail on an open terminal is shown, the application shall draw each pull request landmark recorded after the agent's first timed message as a line across the strip at its place in time, and mark a failed check result on it.")
struct ScrollbackRailForgeTests {
    @Test func landmarksCrossTheStripAtTheirPlaceInTime() {
        let map = ScrollbackMap(totalRows: 1000, marks: [.init(row: 200, kind: .input, eventID: "a"), .init(row: 600, kind: .input, eventID: "b")])
        let entries = ["a": ScrollbackMapEntry(kind: .input, text: "one", timestamp: 1_000, sender: nil),
                       "b": ScrollbackMapEntry(kind: .input, text: "two", timestamp: 2_000, sender: nil)]
        func event(_ time: Double, checks: String?) -> ForgeEvent {
            ForgeEvent(id: UUID(), kind: .pushed, timestamp: time, number: 1, title: "PR", commit: "abc", checks: checks)
        }
        let layout = ScrollbackMapLayout(height: 500, totalRows: 1000)
        let lines = ScrollbackMapOverlay.forgeLines([event(500, checks: nil), event(1_500, checks: "failure"), event(9_000, checks: "success")],
                                                    map: map, entries: entries, layout: layout)
        #expect(lines.map(\.y) == [200, 300])
        #expect(lines.map(\.failed) == [true, false])
    }
}
