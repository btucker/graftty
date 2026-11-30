import SwiftUI
import GrafttyProtocol

/// One message or pull request landmark drawn on an agent card's conversation map.
public struct ConversationMapBlock: Equatable, Identifiable {
    public enum Kind: Equatable { case input, reply, incoming, forge(failed: Bool) }

    /// The timeline event id, or the forge event's id.
    public let id: String
    public let kind: Kind
    /// The scrollback row the block is drawn at.
    public let row: Int
    /// Where a jump goes. Rows change when staging resizes a terminal, so a jump
    /// finds a message again and counts rows from it (CONTEXT-100).
    public let anchor: Anchor
    /// The pointer target: the block's lines plus a little slack.
    public let frame: CGRect
    public let lines: [CGRect]

    public struct Anchor: Equatable, Sendable {
        public let eventID: String
        public let offset: Int
        public init(eventID: String, offset: Int) { self.eventID = eventID; self.offset = offset }
    }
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
            return ConversationMapBlock(id: mark.eventID, kind: kind, row: mark.row,
                                        anchor: .init(eventID: mark.eventID, offset: 0), frame: frame, lines: lines)
        }
        let timed = map.marks.compactMap { mark in entries[mark.eventID]?.timestamp.map { (mark: mark, timestamp: $0) } }
        for event in forge {
            guard let row = forgeRow(for: event, marks: timed.map { ($0.mark.row, $0.timestamp) }),
                  let before = timed.filter({ $0.timestamp <= event.timestamp }).max(by: { $0.timestamp < $1.timestamp })?.mark else { continue }
            let y = layout.y(forRow: row).rounded() - 1
            blocks.append(ConversationMapBlock(id: event.id.uuidString, kind: .forge(failed: event.checksFailed), row: row,
                anchor: .init(eventID: before.eventID, offset: row - before.row),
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

    static func draw(_ blocks: [ConversationMapBlock], in context: inout GraphicsContext, palette: ScrollbackMapPalette,
                     foreground: Color, hoveredID: String? = nil) {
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
            if block.id == hoveredID {
                context.stroke(Path(roundedRect: block.frame.insetBy(dx: 5, dy: -1), cornerRadius: 3),
                               with: .color(foreground.opacity(0.9)), lineWidth: 1)
            }
        }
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
    let timeline: WorktreeTimeline
    let recovery: ScrollbackMapRecovery?
    let forge: [ForgeEvent]
    let foreground: Color
    /// Derived once per parent update, not on every viewport report that redraws this body.
    private let messages: [ScrollbackMap.Message]
    @State private var hostID = UUID()
    /// Where the pointer is over the card, in the canvas's own space. The card
    /// tracks it, because the card's drag source sits above this view.
    let pointer: CGPoint?
    let onHover: (ConversationMapBlock?) -> Void
    @State private var hoveredID: String?
    @Environment(\.colorScheme) private var colorScheme

    public init(model: ScrollbackMapModel, timeline: WorktreeTimeline, recovery: ScrollbackMapRecovery? = nil,
                forge: [ForgeEvent], foreground: Color, pointer: CGPoint?,
                onHover: @escaping (ConversationMapBlock?) -> Void) {
        self.model = model; self.timeline = timeline; self.recovery = recovery
        self.forge = forge; self.foreground = foreground
        self.pointer = pointer; self.onHover = onHover
        messages = ScrollbackMap.messages(in: timeline)
    }

    public var body: some View {
        GeometryReader { geometry in
            let blocks = ConversationMapLayout.blocks(map: model.map, entries: model.entries, forge: forge,
                                                      viewport: model.viewport, size: geometry.size)
            let palette = ScrollbackMapPalette(scheme: colorScheme)
            Canvas { context, size in
                ConversationMapLayout.draw(blocks, in: &context, palette: palette, foreground: foreground, hoveredID: hoveredID)
                if let band = ConversationMapLayout.viewportBand(map: model.map, viewport: model.viewport, size: size) {
                    context.stroke(Path(roundedRect: band, cornerRadius: 4), with: .color(foreground.opacity(0.5)), lineWidth: 1.5)
                }
            }
            .onChange(of: pointer) { _, point in
                let block = point.flatMap { ConversationMapLayout.block(at: $0, in: blocks) }
                guard block?.id != hoveredID else { return }
                hoveredID = block?.id
                onHover(block)
            }
        }
        .onAppear {
            model.update(timeline: timeline, recovery: recovery)
            model.setVisible(true, for: hostID)
        }
        .onDisappear { model.setVisible(false, for: hostID) }
        .onChange(of: messages) { _, _ in model.update(timeline: timeline, recovery: recovery) }
        .onChange(of: recovery?.id) { _, _ in model.update(timeline: timeline, recovery: recovery) }
        .accessibilityHidden(true)
    }
}

/// A conversation map drawn from a map the host located (CONTEXT-96): the card
/// holds no terminal, so it shows no viewport.
public struct ConversationMapSketch: View {
    let map: ScrollbackMap
    let entries: [String: ScrollbackMapEntry]
    let forge: [ForgeEvent]
    let foreground: Color
    @Environment(\.colorScheme) private var colorScheme

    public init(map: ScrollbackMap, entries: [String: ScrollbackMapEntry], forge: [ForgeEvent], foreground: Color) {
        self.map = map; self.entries = entries; self.forge = forge; self.foreground = foreground
    }

    public var body: some View {
        Canvas { context, size in
            let blocks = ConversationMapLayout.blocks(map: map, entries: entries, forge: forge, size: size)
            ConversationMapLayout.draw(blocks, in: &context, palette: ScrollbackMapPalette(scheme: colorScheme), foreground: foreground)
        }
        .accessibilityHidden(true)
    }
}

/// What a hovered block says: the message's sender, age and text, or a
/// landmark's commit, pull request and check result.
public struct ConversationMapPreview: View {
    let block: ConversationMapBlock
    let entry: ScrollbackMapEntry?
    let event: ForgeEvent?
    let foreground: Color
    let background: Color
    @Environment(\.colorScheme) private var colorScheme

    public init(block: ConversationMapBlock, model: ScrollbackMapModel, forge: [ForgeEvent], foreground: Color, background: Color) {
        self.block = block; self.foreground = foreground; self.background = background
        entry = model.entries[block.id]
        event = forge.first { $0.id.uuidString == block.id }
    }

    static func forgeHeading(_ event: ForgeEvent) -> String {
        let action: String
        switch event.kind {
        case .opened: action = "Opened"
        case .pushed: action = "Pushed"
        case .merged: action = "Merged"
        case .closed: action = "Closed"
        }
        let checks: String? = switch event.checks {
        case "success": "checks passed"
        case "failure": "checks failed"
        case "pending": "checks running"
        default: nil
        }
        return ([action + (event.shortCommit.map { " \($0)" } ?? ""), "#\(event.number)", checks].compactMap { $0 }).joined(separator: " · ")
    }

    public var body: some View {
        let palette = ScrollbackMapPalette(scheme: colorScheme)
        VStack(alignment: .leading, spacing: 2) {
            if let event {
                Text(Self.forgeHeading(event)).font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(event.checksFailed ? Color.red : foreground.opacity(0.8))
                Text(event.title).font(.system(size: 12)).lineLimit(2)
            } else if let entry {
                Text(entry.heading()).font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(entry.kind == .input ? palette.input : entry.isIncomingPeer ? palette.incomingPeer : palette.peer)
                Text(entry.text).font(.system(size: 12)).lineLimit(5)
            }
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 9).padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(background, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(foreground.opacity(0.25)) }
        .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
        .allowsHitTesting(false)
    }
}
