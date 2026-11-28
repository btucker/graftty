import SwiftUI
import GrafttyProtocol

/// One message or pull request landmark drawn on an agent card's conversation map.
public struct ConversationMapBlock: Equatable, Identifiable {
    public enum Kind: Equatable { case input, reply, incoming, forge(failed: Bool) }

    /// The timeline event id, or the forge event's id.
    public let id: String
    public let kind: Kind
    /// The scrollback row a jump goes to.
    public let row: Int
    /// The pointer target: the block's lines plus a little slack.
    public let frame: CGRect
    public let lines: [CGRect]
}

/// @spec CONTEXT-93
/// Lays an agent's conversation out as miniature lines of text across its card.
public enum ConversationMapLayout {
    public static let lineHeight: CGFloat = 2
    public static let linePitch: CGFloat = 3
    public static let inset: CGFloat = 10
    static let charactersPerLine = 60
    static let maximumLines = 12

    /// Blocks top to bottom. A message starting within a line of the block above it is left to that block.
    public static func blocks(map: ScrollbackMap?, entries: [String: ScrollbackMapEntry], forge: [ForgeEvent] = [],
                              viewport: ScrollbackViewport = .empty, size: CGSize) -> [ConversationMapBlock] {
        guard let map, size.height > linePitch, size.width > inset * 2 else { return [] }
        let layout = ScrollbackMapLayout(height: size.height, map: map, viewport: viewport, scale: .recent)
        let width = size.width - inset * 2
        var placed: [(mark: ScrollbackMap.Mark, y: CGFloat)] = []
        for mark in map.marks where entries[mark.eventID] != nil {
            let y = layout.y(forRow: mark.row).rounded()
            if let last = placed.last, y < last.y + linePitch { continue }
            placed.append((mark, y))
        }
        var blocks: [ConversationMapBlock] = placed.indices.compactMap { index in
            let (mark, y) = placed[index]
            guard let entry = entries[mark.eventID] else { return nil }
            let ceiling = index + 1 < placed.count ? placed[index + 1].y : size.height
            let fitting = max(1, Int((ceiling - y) / linePitch))
            let wanted = min(maximumLines, max(1, (entry.text.count + charactersPerLine - 1) / charactersPerLine))
            let count = min(wanted, fitting)
            var seed = Seed(mark.eventID)
            let lines = (0..<count).map { line -> CGRect in
                let fraction: CGFloat
                if count == 1 {
                    fraction = max(0.12, min(0.85, CGFloat(entry.text.count) / CGFloat(charactersPerLine) * 0.85))
                } else if line == count - 1 {
                    fraction = 0.25 + 0.35 * seed.next()
                } else {
                    fraction = 0.7 + 0.18 * seed.next()
                }
                return CGRect(x: inset, y: y + CGFloat(line) * linePitch, width: (width * fraction).rounded(), height: lineHeight)
            }
            let kind: ConversationMapBlock.Kind = entry.kind == .input ? .input : entry.isIncomingPeer ? .incoming : .reply
            let frame = CGRect(x: 0, y: y - 1, width: size.width, height: CGFloat(count) * linePitch + 1)
            return ConversationMapBlock(id: mark.eventID, kind: kind, row: mark.row, frame: frame, lines: lines)
        }
        let timed = map.marks.compactMap { mark in entries[mark.eventID]?.timestamp.map { (row: mark.row, timestamp: $0) } }
        for event in forge {
            guard let row = forgeRow(for: event, marks: timed) else { continue }
            let y = layout.y(forRow: row).rounded() - 1
            blocks.append(ConversationMapBlock(id: event.id.uuidString, kind: .forge(failed: event.checksFailed), row: row,
                frame: CGRect(x: 0, y: y - 3, width: size.width, height: 7),
                lines: [CGRect(x: 0, y: y, width: size.width, height: 1)]))
        }
        return blocks.sorted { $0.frame.minY < $1.frame.minY }
    }

    /// Where a landmark sits among an agent's timed messages: between the ones before and
    /// after it in proportion to the time elapsed, or nil when it precedes them all.
    public static func forgeRow(for event: ForgeEvent, marks: [(row: Int, timestamp: Double)]) -> Int? {
        let ordered = marks.sorted { $0.timestamp < $1.timestamp }
        guard let before = ordered.last(where: { $0.timestamp <= event.timestamp }) else { return nil }
        guard let after = ordered.first(where: { $0.timestamp > event.timestamp }), after.timestamp > before.timestamp else { return before.row }
        let fraction = (event.timestamp - before.timestamp) / (after.timestamp - before.timestamp)
        return before.row + Int((Double(after.row - before.row) * fraction).rounded())
    }

    /// The block under `point`. A landmark wins over the message it crosses.
    public static func block(at point: CGPoint, in blocks: [ConversationMapBlock]) -> ConversationMapBlock? {
        let hits = blocks.filter { $0.frame.contains(point) }
        return hits.first { if case .forge = $0.kind { true } else { false } } ?? hits.last
    }

    /// The band of rows the terminal shows.
    public static func viewportBand(map: ScrollbackMap?, viewport: ScrollbackViewport, size: CGSize) -> CGRect? {
        guard let map, viewport.length > 0, size.height > 0 else { return nil }
        let box = ScrollbackMapLayout(height: size.height, map: map, viewport: viewport, scale: .recent).viewportBox(viewport)
        return CGRect(x: 3, y: box.y, width: size.width - 6, height: box.height)
    }

    /// Line widths that stay the same from one draw to the next.
    private struct Seed {
        private var state: UInt64
        init(_ text: String) { state = text.utf8.reduce(14_695_981_039_346_656_037) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 } | 1 }
        mutating func next() -> CGFloat {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return CGFloat(state % 1_000) / 1_000
        }
    }
}

/// An agent's conversation drawn across its card: its messages as lines of
/// text, pull request landmarks as hairlines, and the rows the terminal shows.
public struct ConversationMapCanvas: View {
    @ObservedObject var model: ScrollbackMapModel
    let forge: [ForgeEvent]
    let foreground: Color
    /// The block under the pointer, so the card can decide what a click means.
    @Binding var hovered: ConversationMapBlock?
    @Environment(\.colorScheme) private var colorScheme

    public init(model: ScrollbackMapModel, forge: [ForgeEvent], foreground: Color, hovered: Binding<ConversationMapBlock?>) {
        self.model = model; self.forge = forge; self.foreground = foreground; _hovered = hovered
    }

    public var body: some View {
        GeometryReader { geometry in
            let blocks = ConversationMapLayout.blocks(map: model.map, entries: model.entries, forge: forge,
                                                      viewport: model.viewport, size: geometry.size)
            let palette = ScrollbackMapPalette(scheme: colorScheme)
            Canvas { context, size in
                for block in blocks {
                    let color: Color
                    switch block.kind {
                    case .input: color = palette.input.opacity(0.9)
                    case .incoming: color = palette.incomingPeer.opacity(0.9)
                    case .reply: color = palette.peer.opacity(0.42)
                    case .forge(let failed): color = failed ? Color.red.opacity(0.75) : foreground.opacity(0.35)
                    }
                    for line in block.lines {
                        context.fill(Path(roundedRect: line, cornerRadius: line.height / 2), with: .color(color))
                    }
                    if block.id == hovered?.id {
                        context.stroke(Path(roundedRect: block.frame.insetBy(dx: 5, dy: -1), cornerRadius: 3),
                                       with: .color(foreground.opacity(0.9)), lineWidth: 1)
                    }
                }
                if let band = ConversationMapLayout.viewportBand(map: model.map, viewport: model.viewport, size: size) {
                    context.stroke(Path(roundedRect: band, cornerRadius: 4), with: .color(foreground.opacity(0.5)), lineWidth: 1.5)
                }
            }
            .onContinuousHover { phase in
                switch phase {
                case .active(let point): hovered = ConversationMapLayout.block(at: point, in: blocks)
                case .ended: hovered = nil
                }
            }
        }
        .onAppear { model.setVisible(true, for: "card") }
        .onDisappear { model.setVisible(false, for: "card") }
        .accessibilityHidden(true)
    }
}
