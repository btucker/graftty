import GrafttyProtocol
import OSLog
import SwiftUI

/// Turns scroll-wheel travel over a rail into steps between messages (CONTEXT-57.18).
struct ScrollbackWheelSteps {
    static let pointsPerStep: CGFloat = 16
    private var travel: CGFloat = 0

    /// Positive steps move to later messages; wheel-down deltas are negative.
    mutating func steps(delta: CGFloat, precise: Bool) -> Int {
        guard precise else { return delta == 0 ? 0 : (delta < 0 ? 1 : -1) }
        travel -= delta
        let steps = Int(travel / Self.pointsPerStep)
        travel -= CGFloat(steps) * Self.pointsPerStep
        return steps
    }

    static func focus(after id: String?, steps: Int, in ids: [String]) -> String? {
        guard let index = id.flatMap(ids.firstIndex(of:)) else { return nil }
        return ids[min(max(index + steps, 0), ids.count - 1)]
    }
}

private let scrollbackLog = Logger(subsystem: "com.graftty.app", category: "scrollback-map")

/// The terminal rows on screen, as the terminal's scrollbar reports them.
public struct ScrollbackViewport: Sendable, Equatable {
    public let offset: Int
    public let length: Int
    public let total: Int
    public init(offset: Int, length: Int, total: Int) {
        self.offset = offset; self.length = length; self.total = total
    }
    public static let empty = ScrollbackViewport(offset: 0, length: 0, total: 0)
}

/// What the scrubber label says about one mark's message.
public struct ScrollbackMapEntry: Sendable, Equatable {
    public let kind: ScrollbackMap.Kind
    public let text: String
    public let timestamp: Double?
    public let sender: String?
    /// Presentation provenance; the stored map classifies local responses as peers too.
    let isIncomingPeer: Bool

    init(kind: ScrollbackMap.Kind, text: String, timestamp: Double?, sender: String?, isIncomingPeer: Bool = false) {
        self.kind = kind; self.text = text; self.timestamp = timestamp; self.sender = sender
        self.isIncomingPeer = isIncomingPeer
    }

    /// The human input and peer messages of a timeline, by event id.
    public static func entries(in timeline: WorktreeTimeline) -> [String: ScrollbackMapEntry] {
        var entries: [String: ScrollbackMapEntry] = [:]
        for event in timeline.events {
            switch event.kind {
            case .user:
                entries[event.id] = ScrollbackMapEntry(kind: .input, text: event.completed, timestamp: event.timestamp, sender: nil)
            case .agentMessage, .agentResponse:
                entries[event.id] = ScrollbackMapEntry(kind: .peer, text: event.completed, timestamp: event.timestamp,
                                                       sender: event.sourceWorktreeName ?? (event.kind == .agentResponse ? event.title : nil),
                                                       isIncomingPeer: event.kind == .agentMessage)
            case .creation, .checkpoint, .system: break
            }
        }
        return entries
    }

    var speaker: String { kind == .input ? "You" : (sender ?? "Peer agent") }

    func relativeAge(at now: Date) -> String? {
        timestamp.flatMap { Self.relativeAge(since: $0, at: now) }
    }

    /// How long before `now` a reference-date `timestamp` was, as now, minutes, hours or days.
    static func relativeAge(since timestamp: TimeInterval, at now: Date) -> String? {
        let elapsed = now.timeIntervalSinceReferenceDate - timestamp
        guard elapsed.isFinite, elapsed < Double(Int.max) else { return nil }
        switch elapsed {
        case ..<60: return "now"
        case ..<3600: return "\(Int(elapsed / 60))m"
        case ..<86400: return "\(Int(elapsed / 3600))h"
        default: return "\(Int(elapsed / 86400))d"
        }
    }

    func heading(relativeTo now: Date = .now) -> String {
        relativeAge(at: now).map { "\(speaker) · \($0)" } ?? speaker
    }
}

/// The scrollback map's geometry: a strip `height` points tall covering `totalRows`
/// rows, where marks closer than `mergeDistance` points draw as one.
public struct ScrollbackMapLayout: Equatable {
    public static let cardSize = CGSize(width: 34, height: 150)
    static let mobileTouchWidth: CGFloat = 44
    static let mobileCollapsedWidth: CGFloat = 8
    static let macGutterWidth: CGFloat = 14
    static let macLensWidth: CGFloat = 26
    private static let focusRadius: CGFloat = 48
    public static let stripInset = EdgeInsets(top: 6, leading: 7, bottom: 6, trailing: 7)
    public static let mergeDistance: CGFloat = 3
    public static let markHeight: CGFloat = 3
    public static let minimumViewportHeight: CGFloat = 4
    /// How close a click must land to a mark to jump to it rather than scrub.
    public static let tapTolerance: CGFloat = 6

    public static var stripHeight: CGFloat { cardSize.height - stripInset.top - stripInset.bottom }

    /// The mobile drawing expands inside a fixed touch width at the pane's right edge.
    static func mobileCardFrame(expansion: CGFloat, height: CGFloat) -> CGRect {
        let width = mobileCollapsedWidth + (cardSize.width - mobileCollapsedWidth) * expansion
        let trailing: CGFloat = 6 * expansion
        return CGRect(x: mobileTouchWidth - width - trailing, y: 0, width: width, height: height)
    }

    /// Input covers the whole card; drawing coordinates begin inside its padding.
    public static func stripY(forCardY y: CGFloat, height: CGFloat = stripHeight) -> CGFloat {
        min(height, max(0, y - stripInset.top))
    }

    public struct Cluster: Equatable, Identifiable {
        public var id: String { marks[0].eventID }
        public let marks: [ScrollbackMap.Mark]
        /// The top of the drawn mark, kept inside the strip.
        public let y: CGFloat
        let height: CGFloat
        var centerY: CGFloat { y + height / 2 }
        /// Human input wins so a merged input never disappears.
        public var kind: ScrollbackMap.Kind { marks.contains { $0.kind == .input } ? .input : .peer }
    }

    struct PresentedMark: Identifiable {
        let cluster: Cluster
        let frame: CGRect
        let kind: ScrollbackMap.Kind
        let isPreviewed: Bool
        var id: String { cluster.id }
        var cornerRadius: CGFloat { kind == .input ? frame.height / 2 : 0 }
    }

    /// How rows map onto the strip.
    public enum Scale: Sendable, Equatable {
        /// Every row takes the same room: the strip is a scrollbar.
        case linear
        /// Logarithmic from the newest row: recent history spreads out and old
        /// history packs together, for a short strip such as a gallery tile's (CONTEXT-57.16).
        case recent

        static let recentSpread: Double = 30

        func fraction(_ rows: Double) -> Double {
            switch self {
            case .linear: rows
            case .recent: 1 - log(1 + Self.recentSpread * (1 - rows)) / log(1 + Self.recentSpread)
            }
        }
    }

    public let height: CGFloat
    public let totalRows: Int
    public let scale: Scale
    var cardHeight: CGFloat { height + Self.stripInset.top + Self.stripInset.bottom }

    public init(height: CGFloat = ScrollbackMapLayout.stripHeight, totalRows: Int, scale: Scale = .linear) {
        self.height = height
        self.totalRows = max(1, totalRows)
        self.scale = scale
    }

    /// Rows can grow past the last scan, so the live viewport total wins when larger.
    public init(height: CGFloat = ScrollbackMapLayout.stripHeight, map: ScrollbackMap, viewport: ScrollbackViewport,
                scale: Scale = .linear) {
        self.init(height: height, totalRows: max(map.totalRows, viewport.total), scale: scale)
    }

    public func y(forRow row: Int) -> CGFloat {
        CGFloat(scale.fraction(Double(min(max(row, 0), totalRows)) / Double(totalRows))) * height
    }

    public func row(forY y: CGFloat) -> Int {
        guard height > 0 else { return 0 }
        var lower = 0
        var upper = totalRows
        while upper - lower > 1 {
            let middle = lower + (upper - lower) / 2
            if self.y(forRow: middle) <= y { lower = middle } else { upper = middle }
        }
        return lower
    }

    public func clusters(_ marks: [ScrollbackMap.Mark]) -> [Cluster] {
        var groups: [[(mark: ScrollbackMap.Mark, y: CGFloat)]] = []
        for mark in marks.sorted(by: { $0.row < $1.row }) {
            let y = y(forRow: mark.row)
            // Group by the first center before resolving rendered overlaps below.
            if let first = groups.last?.first, y - first.y < Self.mergeDistance {
                groups[groups.count - 1].append((mark, y))
            } else {
                groups.append([(mark, y)])
            }
        }
        let initialClusters = groups.map { group in
            let mean = group.map(\.y).reduce(0, +) / CGFloat(group.count)
            return cluster(group.map(\.mark), centeredAt: mean)
        }
        var clusters: [Cluster] = []
        for var next in initialClusters {
            while let previous = clusters.last, previous.y + previous.height > next.y {
                clusters.removeLast()
                let count = previous.marks.count + next.marks.count
                let center = ((previous.y + previous.height / 2) * CGFloat(previous.marks.count)
                    + (next.y + next.height / 2) * CGFloat(next.marks.count)) / CGFloat(count)
                next = cluster(previous.marks + next.marks, centeredAt: center)
            }
            clusters.append(next)
        }
        return clusters
    }

    private func cluster(_ marks: [ScrollbackMap.Mark], centeredAt center: CGFloat) -> Cluster {
        let size = min(height, Self.markHeight)
        return Cluster(marks: marks, y: min(max(0, center - size / 2), height - size), height: size)
    }

    /// Grow bars inward and stop vertical growth at the midpoint to either neighbor.
    /// The clusters and row mapping stay independent of pointer position.
    func presentedMarks(_ marks: [ScrollbackMap.Mark], width: CGFloat, maximumWidth: CGFloat,
                        focusY: CGFloat?, previewedMark: ScrollbackMap.Mark? = nil,
                        muted: Bool = false) -> [PresentedMark] {
        let clusters = clusters(marks)
        return clusters.indices.map { index in
            let cluster = clusters[index]
            let selectedMark = previewedMark.flatMap { cluster.marks.contains($0) ? $0 : nil }
            let previewed = selectedMark != nil
            let center = cluster.centerY
            let influence = focusY.map { max(0, 1 - abs($0 - center) / Self.focusRadius) } ?? 0
            let strength = previewed ? 1 : influence * influence
            let top = index > 0 ? (clusters[index - 1].centerY + center) / 2 : 0
            let bottom = index + 1 < clusters.count ? (center + clusters[index + 1].centerY) / 2 : height
            let baseHeight = muted ? min(2, cluster.height) : cluster.height
            let halfHeight = min(baseHeight * (1 + 1.8 * strength) / 2, center - top, bottom - center)
            let kind = selectedMark?.kind ?? cluster.kind
            let baseWidth = width * (kind == .input ? 0.85 : 0.55)
            let peakWidth = maximumWidth * (kind == .input ? 1 : 0.7)
            let barWidth = baseWidth + (peakWidth - baseWidth) * strength
            let x = min(-barWidth / 2, width / 2 - barWidth)
            let frame = CGRect(x: x, y: center - halfHeight, width: barWidth, height: halfHeight * 2)
            return PresentedMark(cluster: cluster, frame: frame, kind: kind, isPreviewed: previewed)
        }
    }

    /// The viewport box's top and height, at least `minimumViewportHeight` and inside the strip.
    public func viewportBox(_ viewport: ScrollbackViewport) -> (y: CGFloat, height: CGFloat) {
        let offset = min(totalRows, max(0, viewport.offset))
        let end = offset + min(totalRows - offset, max(0, viewport.length))
        let top = y(forRow: offset)
        let boxHeight = min(height, max(Self.minimumViewportHeight, y(forRow: end) - top))
        return (min(top, height - boxHeight), boxHeight)
    }

    public func nearestMark(in map: ScrollbackMap, toY y: CGFloat) -> ScrollbackMap.Mark? {
        map.marks.min { abs(self.y(forRow: $0.row) - y) < abs(self.y(forRow: $1.row) - y) }
    }

    /// Preview and jump using the kind the cluster actually displays.
    func previewTarget(in map: ScrollbackMap, atY y: CGFloat, isIncoming: (String) -> Bool = { _ in false })
        -> ScrollbackMap.Mark? {
        target(in: map, atY: y, tolerance: .infinity, isIncoming: isIncoming)
    }

    public func tapTarget(in map: ScrollbackMap, atY y: CGFloat, isIncoming: (String) -> Bool = { _ in false })
        -> ScrollbackMap.Mark? {
        target(in: map, atY: y, tolerance: Self.tapTolerance, isIncoming: isIncoming)
    }

    private func target(in map: ScrollbackMap, atY y: CGFloat, tolerance: CGFloat, isIncoming: (String) -> Bool)
        -> ScrollbackMap.Mark? {
        guard let cluster = clusters(map.marks).min(by: { abs($0.centerY - y) < abs($1.centerY - y) }),
              abs(cluster.centerY - y) <= tolerance else { return nil }
        let incoming = cluster.kind == .peer && cluster.marks.contains { isIncoming($0.eventID) }
        return cluster.marks.filter {
            $0.kind == cluster.kind && (!incoming || isIncoming($0.eventID))
        }.min { abs(self.y(forRow: $0.row) - y) < abs(self.y(forRow: $1.row) - y) }
    }

    /// The viewport top that centers the row under the pointer or finger.
    public func scrubTopRow(atY y: CGFloat, viewportLength: Int) -> Int {
        max(0, row(forY: y) - max(0, viewportLength) / 2)
    }

    /// Several inputs can share the orange bar of a merged cluster.
    func previewAnchors(in map: ScrollbackMap, focused: ScrollbackMap.Mark?) -> [(mark: ScrollbackMap.Mark, y: CGFloat)] {
        clusters(map.marks).flatMap { cluster in
            cluster.marks.compactMap { mark in
                guard mark.kind == .input || mark == focused else { return nil }
                return (mark, cluster.centerY)
            }
        }
    }

    /// The next newer (`forward`) or older mark from `current`; the newest when nothing is current.
    public static func adjacentMark(in map: ScrollbackMap, from current: String?, forward: Bool) -> ScrollbackMap.Mark? {
        guard let index = current.flatMap({ id in map.marks.firstIndex { $0.eventID == id } }) else {
            return map.marks.last
        }
        let next = index + (forward ? 1 : -1)
        return map.marks.indices.contains(next) ? map.marks[next] : map.marks[index]
    }

    public static func interactionAnimation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .smooth(duration: 0.22)
    }

    /// On mobile the card's top sits this far below the top of the pane's floating
    /// top-right controls (Worktree context and resource buttons), so the two never overlap.
    public static func topInset(belowControlsAt controlsTop: CGFloat, controlsHeight: CGFloat, spacing: CGFloat = 8) -> CGFloat {
        controlsTop + max(0, controlsHeight) + spacing
    }
}

/// Opaque, appearance-aware colors keep the marks legible against terminal output.
struct ScrollbackMapPalette {
    let backing: Color
    let input: Color
    let peer: Color
    let incomingPeer: Color
    let viewport: Color

    init(scheme: ColorScheme) {
        let dark = scheme == .dark
        backing = Color(white: dark ? 0.12 : 0.96)
        input = dark ? Color(red: 1, green: 0.67, blue: 0.31) : Color(red: 0.52, green: 0.25, blue: 0)
        peer = dark ? Color(red: 0.38, green: 0.89, blue: 0.99) : Color(red: 0.02, green: 0.34, blue: 0.42)
        incomingPeer = PeerMessageStyle.color(in: scheme)
        viewport = dark ? .white : .black
    }

    func mark(_ kind: ScrollbackMap.Kind, incoming: Bool = false, muted: Bool = false) -> Color {
        (kind == .input ? input : (incoming ? incomingPeer : peer)).opacity(muted ? 0.82 : 1)
    }
}

/// Animates only the mobile card's horizontal expansion.
private struct ScrollbackMapExpansion<Content: View>: View, Animatable {
    var amount: CGFloat
    var content: (CGFloat) -> Content

    var animatableData: CGFloat {
        get { amount }
        set { amount = newValue }
    }

    var body: some View {
        content(amount).transaction { $0.animation = nil }
    }
}

/// @spec CONTEXT-34
/// While an agent pane contains located messages, the application shall show a map of the entire scrollback with marks for human inputs, peer messages, and agent responses, merge marks closer than three points or whose bars overlap, and outline the visible rows. If no message is located, then the application shall hide the map.
public struct ScrollbackMapOverlay: View {
    let map: ScrollbackMap
    let viewport: ScrollbackViewport
    let entries: [String: ScrollbackMapEntry]
    let gists: PeerMessageGistProvider
    let scroll: (Int) -> Void
    /// A gallery tile's rail: activating a message reports it instead of
    /// scrolling, and a scrub only previews until it is released.
    let jump: ((String) -> Void)?
    /// Pull request landmarks, drawn as lines across the strip (CONTEXT-95).
    var forge: [ForgeEvent] = []
    private let scale: ScrollbackMapLayout.Scale
    private let availableHeight: CGFloat
    private let availableWidth: CGFloat
    /// Room above and below the rail that preview cards may use, so a short
    /// tile rail can show cards beyond its tile.
    private let previewOverhang: CGFloat
    @State private var hover: CGFloat?
    /// The message whose row the pointer is over inside a preview card (CONTEXT-57.17).
    @State private var cardFocus: String?
    /// The message the scroll wheel stepped to, until the pointer moves (CONTEXT-57.18).
    @State private var wheelFocus: String?
    @State private var wheelSteps = ScrollbackWheelSteps()
    #if os(macOS)
    @State private var previewArea: CGRect?
    @State private var previewRows: [String: CGRect] = [:]
    #else
    @State private var previewReleasedAt: Date?
    #endif
    @State private var scrub: CGFloat?
    // GestureState clears on cancellation, so an interrupted touch cannot leave the map expanded.
    @GestureState private var touch: CGFloat?
    @State private var accessibilityMark: String?
    @State private var responseGist: (entry: ScrollbackMapEntry, gist: PeerMessageGist)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.layoutDirection) private var layoutDirection

    public init(map: ScrollbackMap, viewport: ScrollbackViewport, entries: [String: ScrollbackMapEntry],
                gists: PeerMessageGistProvider = .shared, availableHeight: CGFloat = ScrollbackMapLayout.cardSize.height,
                availableWidth: CGFloat = 360, previewOverhang: CGFloat = 0,
                scale: ScrollbackMapLayout.Scale = .linear,
                jump: ((String) -> Void)? = nil, scroll: @escaping (Int) -> Void) {
        self.init(map: map, viewport: viewport, entries: entries, gists: gists, availableHeight: availableHeight,
                  availableWidth: availableWidth, previewOverhang: previewOverhang, scale: scale, focusY: nil, jump: jump, scroll: scroll)
    }

    func forge(_ events: [ForgeEvent]) -> ScrollbackMapOverlay {
        var copy = self
        copy.forge = events
        return copy
    }

    struct PreviewFrame: Equatable { var top: CGFloat; var height: CGFloat }

    /// Where the preview cards may sit, relative to the rail's top.
    static func previewFrame(railHeight: CGFloat, overhang: CGFloat) -> PreviewFrame {
        PreviewFrame(top: -overhang, height: railHeight + 2 * overhang)
    }

    /// `focusY` starts the overlay mid-scrub, for rendering tests.
    init(map: ScrollbackMap, viewport: ScrollbackViewport, entries: [String: ScrollbackMapEntry],
         gists: PeerMessageGistProvider, availableHeight: CGFloat = ScrollbackMapLayout.cardSize.height,
         availableWidth: CGFloat = 360, previewOverhang: CGFloat = 0, scale: ScrollbackMapLayout.Scale = .linear,
         focusY: CGFloat?, jump: ((String) -> Void)? = nil, scroll: @escaping (Int) -> Void) {
        self.map = map; self.viewport = viewport; self.entries = entries; self.gists = gists; self.scroll = scroll
        self.jump = jump
        self.scale = scale
        self.availableHeight = availableHeight
        self.availableWidth = availableWidth
        self.previewOverhang = previewOverhang
        _scrub = State(initialValue: focusY.map { $0 + ScrollbackMapLayout.stripInset.top })
    }

    private var interactionY: CGFloat? { touch ?? scrub ?? hover }
    private var isActive: Bool { interactionY != nil }

    /// The mark the rail position points at.
    private func railMark(in layout: ScrollbackMapLayout) -> ScrollbackMap.Mark? {
        guard let interactionY else { return nil }
        let y = ScrollbackMapLayout.stripY(forCardY: interactionY, height: layout.height)
        return layout.previewTarget(in: map, atY: y) { entries[$0]?.isIncomingPeer == true }
    }

    /// A row the pointer is over inside a card wins over the rail position.
    private func focusedMark(in layout: ScrollbackMapLayout) -> ScrollbackMap.Mark? {
        guard interactionY != nil else { return nil }
        return (wheelFocus ?? cardFocus).flatMap { id in map.marks.first { $0.eventID == id } } ?? railMark(in: layout)
    }

    private func wheel(delta: CGFloat, precise: Bool, layout: ScrollbackMapLayout) {
        let steps = wheelSteps.steps(delta: delta, precise: precise)
        guard steps != 0 else { return }
        let ids = map.marks.map(\.eventID).filter { entries[$0] != nil }
        if let next = ScrollbackWheelSteps.focus(after: focusedMark(in: layout)?.eventID, steps: steps, in: ids) { wheelFocus = next }
    }

    private func layout(cardHeight: CGFloat) -> ScrollbackMapLayout {
        let inset = ScrollbackMapLayout.stripInset
        return ScrollbackMapLayout(height: max(0, cardHeight - inset.top - inset.bottom), map: map, viewport: viewport, scale: scale)
    }

    /// The mobile map runs the height of its terminal (CONTEXT-49).
    private var mobileLayout: ScrollbackMapLayout { layout(cardHeight: availableHeight) }

    public var body: some View {
        #if os(macOS)
        let layout = layout(cardHeight: availableHeight)
        #else
        let layout = mobileLayout
        #endif
        if !map.marks.isEmpty, layout.height >= ScrollbackMapLayout.markHeight {
            let mark = focusedMark(in: layout)
            let response = mark.flatMap { entries[$0.eventID] }.flatMap { $0.kind == .peer ? $0 : nil }
            inputCard(layout: layout, previewedMark: mark)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Scrollback map")
                .accessibilityValue(accessibilityValue)
                .accessibilityHint("Swipe up or down to move between messages in the terminal")
                .accessibilityAdjustableAction { direction in
                    let forward = direction == .increment
                    guard let mark = ScrollbackMapLayout.adjacentMark(in: map, from: accessibilityMark, forward: forward) else { return }
                    accessibilityMark = mark.eventID
                    if jump == nil { scroll(mark.row) }
                }
                .modifier(ScrollbackMapJumpAction(jump: jump, eventID: accessibilityMark))
                .accessibilityIdentifier("terminal.scrollbackMap")
                .preference(key: ScrollbackMapActive.self, value: isActive)
                .overlay(alignment: .topTrailing) {
                    if let interactionY {
                        previews(layout: layout, focused: mark, focusY: interactionY)
                    }
                }
                #if os(macOS)
                .onPreferenceChange(ScrollbackPreviewArea.self) { previewArea = $0 }
                .onPreferenceChange(ScrollbackPreviewRows.self) { previewRows = $0 }
                #endif
                .task(id: response) {
                    responseGist = nil
                    if let response, let gist = await Self.gist(for: response, from: gists) {
                        responseGist = (response, gist)
                    }
                }
        }
    }

    @ViewBuilder
    private func previews(layout: ScrollbackMapLayout, focused: ScrollbackMap.Mark?, focusY: CGFloat) -> some View {
        #if os(macOS)
        let railCenter = ScrollbackMapLayout.macGutterWidth / 2
        let gap = railCenter + ScrollbackMapLayout.macLensWidth + 5
        let preferredWidth = ScrollbackMapLabel.defaultWidth
        let maximumShift: CGFloat = 24
        let maximumGap: CGFloat = 28
        let maximumSpan: CGFloat = 96
        #else
        let frame = ScrollbackMapLayout.mobileCardFrame(expansion: 1, height: layout.cardHeight)
        let railCenter = ScrollbackMapLayout.mobileTouchWidth - frame.midX
        let gap = ScrollbackMapLayout.mobileTouchWidth + 4
        let preferredWidth: CGFloat = 154
        let maximumShift: CGFloat = 16
        let maximumGap: CGFloat = 36
        let maximumSpan: CGFloat = 64
        #endif
        let cardWidth = min(preferredWidth, availableWidth - gap)
        if cardWidth > 24 {
            let frame = Self.previewFrame(railHeight: availableHeight, overhang: previewOverhang)
            let previews = layout.previewAnchors(in: map, focused: focused).compactMap { mark, y in
                entries[mark.eventID].map {
                    ScrollbackMapPreview(id: mark.eventID, entry: $0, y: y + ScrollbackMapLayout.stripInset.top - frame.top)
                }
            }
            let groups = ScrollbackMapPreviewGroup.group(previews, maximumGap: maximumGap, maximumSpan: maximumSpan)
            ScrollbackMapPreviews(groups: groups, height: frame.height, cardWidth: cardWidth,
                                  gap: gap, railCenter: railCenter, focusY: focusY - frame.top, maximumShift: maximumShift,
                                  focusedID: focused?.eventID, windowID: wheelFocus ?? railMark(in: layout)?.eventID,
                                  hoveredID: wheelFocus ?? cardFocus, onWheel: { wheel(delta: $0, precise: $1, layout: layout) },
                                  responseGist: responseGist) { firstID in
                if let jump { jump(firstID) } else if let row = map.row(for: firstID) { scroll(row) }
                #if !os(macOS)
                scrub = nil
                previewReleasedAt = nil
                #endif
            }
            .offset(y: frame.top)
            #if os(macOS)
            // The offset moves the cards but not the area they report, which the
            // pointer uses to keep them open on its way from the rail.
            .transformPreference(ScrollbackPreviewArea.self) { $0 = $0?.offsetBy(dx: 0, dy: frame.top) }
            .transformPreference(ScrollbackPreviewRows.self) { $0 = $0.mapValues { $0.offsetBy(dx: 0, dy: frame.top) } }
            #endif
        }
    }

    private func inputCard(layout: ScrollbackMapLayout, previewedMark: ScrollbackMap.Mark?) -> some View {
        #if os(macOS)
        let content = strip(layout: layout, width: 9, maximumMarkWidth: ScrollbackMapLayout.macLensWidth,
                            muted: !isActive, growsInward: true, previewedMark: previewedMark)
            .frame(width: ScrollbackMapLayout.macGutterWidth)
        return ScrollbackMapPointerInput(content: AnyView(content),
            previewArea: previewArea, previewRows: previewRows,
            onHover: { hover = $0; cardFocus = nil; wheelFocus = nil },
            onHoverRow: { if cardFocus != $0 { cardFocus = $0; wheelFocus = nil } },
            onWheel: { wheel(delta: $0, precise: $1, layout: layout) },
            onScrub: { scrub = $0 },
            onDrag: { drag(at: $0, layout: layout) },
            onDragEnd: { finishDrag(at: $0, layout: layout) },
            onClick: { click(at: $0, layout: layout) }
        )
        .frame(width: ScrollbackMapLayout.macGutterWidth, height: layout.cardHeight)
        #else
        return mobileInputCard(layout: layout, previewedMark: previewedMark)
        #endif
    }

    /// Kept available on Mac for rendering and layout regression tests of the mobile presentation.
    var mobileInputCard: some View {
        let layout = mobileLayout
        return mobileInputCard(layout: layout, previewedMark: focusedMark(in: layout))
    }

    private func mobileInputCard(layout: ScrollbackMapLayout, previewedMark: ScrollbackMap.Mark?) -> some View {
        ScrollbackMapExpansion(amount: isActive ? 1 : 0) { expansion in
            let frame = ScrollbackMapLayout.mobileCardFrame(expansion: expansion, height: layout.cardHeight)
            let inset = ScrollbackMapLayout.stripInset.leading * expansion
            let shape = RoundedRectangle(cornerRadius: 3 + 6 * expansion)
            let width = frame.width - inset * 2
            return strip(layout: layout, width: width, maximumMarkWidth: max(width, frame.width - 2),
                         muted: false, previewedMark: previewedMark)
                .frame(width: frame.width, height: frame.height)
                .background(ScrollbackMapPalette(scheme: colorScheme).backing, in: shape)
                .offset(x: frame.minX)
                .frame(width: ScrollbackMapLayout.mobileTouchWidth, height: frame.height, alignment: .topLeading)
        }
        .animation(ScrollbackMapLayout.interactionAnimation(reduceMotion: reduceMotion), value: isActive)
        .contentShape(Rectangle())
        .gesture(scrubGesture(layout: layout))
        #if !os(macOS)
        .task(id: previewReleasedAt) {
            guard previewReleasedAt != nil else { return }
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            scrub = nil
        }
        #endif
        .onContinuousHover { phase in
            switch phase {
            case .active(let point): hover = point.y
            case .ended: hover = nil
            }
        }
    }

    private func strip(layout: ScrollbackMapLayout, width: CGFloat, maximumMarkWidth: CGFloat,
                       muted: Bool, growsInward: Bool = false, previewedMark: ScrollbackMap.Mark?) -> some View {
        let palette = ScrollbackMapPalette(scheme: colorScheme)
        let box = layout.viewportBox(viewport)
        let focusY = interactionY.map { ScrollbackMapLayout.stripY(forCardY: $0, height: layout.height) }
        let marks = layout.presentedMarks(map.marks, width: width, maximumWidth: maximumMarkWidth,
                                         focusY: focusY, previewedMark: previewedMark, muted: muted)
        return ZStack(alignment: .top) {
            if !muted {
                Rectangle().fill(palette.viewport.opacity(focusY == nil ? 0.18 : 0.08)).frame(width: 1)
            }
            RoundedRectangle(cornerRadius: 3)
                .strokeBorder(palette.viewport.opacity(muted ? 0.65 : 0.9), lineWidth: 1)
                .frame(width: width, height: box.height)
                .offset(y: box.y)
            ForEach(Self.forgeLines(forge, map: map, entries: entries, layout: layout), id: \.id) { line in
                Rectangle().fill(line.failed ? Color.red.opacity(0.8) : palette.viewport.opacity(muted ? 0.35 : 0.55))
                    .frame(width: width + 4, height: 1)
                    .offset(y: line.y)
            }
            ForEach(marks) { mark in
                let shape = RoundedRectangle(cornerRadius: mark.cornerRadius)
                let incoming = if mark.isPreviewed, let previewedMark {
                    entries[previewedMark.eventID]?.isIncomingPeer == true
                } else {
                    mark.cluster.marks.contains { entries[$0.eventID]?.isIncomingPeer == true }
                }
                shape.fill(palette.mark(mark.kind, incoming: incoming, muted: muted))
                    .overlay {
                        if mark.isPreviewed {
                            shape.strokeBorder(palette.viewport.opacity(0.9), lineWidth: 0.75)
                        }
                    }
                    .frame(width: mark.frame.width, height: mark.frame.height)
                    .offset(x: growsInward ? mark.frame.midX * (layoutDirection == .leftToRight ? 1 : -1) : 0,
                            y: mark.frame.minY)
            }
        }
        .frame(width: width, height: layout.height, alignment: .top)
        .padding(.vertical, ScrollbackMapLayout.stripInset.top)
    }

    /// Where each landmark recorded after the agent's first timed message crosses the strip.
    static func forgeLines(_ forge: [ForgeEvent], map: ScrollbackMap, entries: [String: ScrollbackMapEntry],
                           layout: ScrollbackMapLayout) -> [(id: UUID, y: CGFloat, failed: Bool)] {
        guard !forge.isEmpty else { return [] }
        let timed = map.marks.compactMap { mark in entries[mark.eventID]?.timestamp.map { (row: mark.row, timestamp: $0) } }
        return forge.compactMap { event in
            ConversationMapLayout.forgeRow(for: event, marks: timed).map { (event.id, layout.y(forRow: $0), event.checksFailed) }
        }
    }

    private func scrubGesture(layout: ScrollbackMapLayout) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .simultaneously(with: SpatialTapGesture())
            .updating($touch) { gestures, touch, _ in
                touch = gestures.first?.location.y
            }
            .onChanged { gestures in
                if let value = gestures.first, hasMoved(value) { drag(at: value.location.y, layout: layout) }
            }
            .onEnded { gestures in
                #if !os(macOS)
                if let y = gestures.first?.location.y ?? gestures.second?.location.y {
                    scrub = y
                    previewReleasedAt = .now
                }
                #endif
                if let value = gestures.first, hasMoved(value) {
                    finishDrag(at: value.location.y, layout: layout)
                } else if let y = gestures.second?.location.y {
                    click(at: y, layout: layout)
                }
            }
    }

    private func hasMoved(_ value: DragGesture.Value) -> Bool {
        abs(value.translation.height) >= 2 || abs(value.translation.width) >= 2
    }

    /// A live scrub scrolls the terminal; a tile's rail only previews.
    private func drag(at cardY: CGFloat, layout: ScrollbackMapLayout) {
        guard jump == nil else { return }
        let y = ScrollbackMapLayout.stripY(forCardY: cardY, height: layout.height)
        scroll(layout.scrubTopRow(atY: y, viewportLength: viewport.length))
    }

    /// A tile's rail jumps to the message its preview shows where the scrub ends.
    func finishDrag(at cardY: CGFloat, layout: ScrollbackMapLayout) {
        guard let jump else { return drag(at: cardY, layout: layout) }
        let y = ScrollbackMapLayout.stripY(forCardY: cardY, height: layout.height)
        if let mark = layout.previewTarget(in: map, atY: y, isIncoming: { entries[$0]?.isIncomingPeer == true }) {
            jump(mark.eventID)
        }
    }

    func click(at cardY: CGFloat, layout: ScrollbackMapLayout) {
        // The wheel moved the focus off the pointer's own message: go where the focus is (CONTEXT-57.18).
        if let mark = wheelFocus.flatMap({ id in map.marks.first { $0.eventID == id } }) {
            if let jump { jump(mark.eventID) } else { scroll(mark.row) }
            return
        }
        let y = ScrollbackMapLayout.stripY(forCardY: cardY, height: layout.height)
        let target = layout.tapTarget(in: map, atY: y) { entries[$0]?.isIncomingPeer == true }
        if let jump {
            let mark = target ?? layout.previewTarget(in: map, atY: y, isIncoming: { entries[$0]?.isIncomingPeer == true })
            if let mark { jump(mark.eventID) }
            return
        }
        scroll(target?.row ?? layout.scrubTopRow(atY: y, viewportLength: viewport.length))
    }

    private var accessibilityValue: String {
        let mark = accessibilityMark.flatMap { id in map.marks.first { $0.eventID == id } }
            ?? map.nearestMark(toRow: viewport.offset)
        guard let mark, let index = map.marks.firstIndex(of: mark), let entry = entries[mark.eventID] else {
            return "\(map.marks.count) messages"
        }
        let text = entry.kind == .peer ? PeerMessageGist.immediate(entry.text).text : entry.text
        return "\(index + 1) of \(map.marks.count), \(entry.heading()): \(text)"
    }

    /// A peer entry's gist; nil for human input, or once the label's task was
    /// cancelled because focus moved to another mark while it generated.
    static func gist(for entry: ScrollbackMapEntry?, from gists: PeerMessageGistProvider) async -> PeerMessageGist? {
        guard let entry, entry.kind == .peer else { return nil }
        let gist = await gists.gist(for: entry.text)
        return Task.isCancelled ? nil : gist
    }
}

/// The scrubber's label: the human input verbatim, or the peer gist with its sparkle.
struct ScrollbackMapLabel: View {
    static let defaultWidth: CGFloat = 200
    let entry: ScrollbackMapEntry
    /// Nil for human input, which is never summarized.
    let gist: PeerMessageGist?
    var width = ScrollbackMapLabel.defaultWidth
    var now = Date.now
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(entry.speaker).lineLimit(1)
                if let age = entry.relativeAge(at: now) {
                    Text("· \(age)").monospacedDigit().fixedSize().foregroundStyle(Color.secondary)
                }
            }
            .font(.caption2.weight(.medium))
            .foregroundStyle(ScrollbackMapPalette(scheme: colorScheme).mark(entry.kind, incoming: entry.isIncomingPeer))
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if gist?.isGenerated == true {
                    Image(systemName: "sparkles").font(.caption2).foregroundStyle(.secondary)
                }
                Text(gist?.text ?? entry.text)
                    .font(.caption)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .modifier(ScrollbackMapPreviewFrame(width: width))
    }
}

/// @spec CONTEXT-57.13
/// While a scrollback map preview card is shown, the application shall draw it on a nearly opaque backing lighter than a dark terminal, so terminal text behind the card does not show through.
struct ScrollbackMapPreviewFrame: ViewModifier {
    let width: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let dark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: 8)
        content
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .frame(width: width, alignment: .leading)
            .background {
                // A translucent material let terminal text read through the card.
                shape.fill(.thickMaterial)
                shape.fill(Color(white: dark ? 0.235 : 0.985).opacity(0.94))
            }
            .overlay(shape.strokeBorder(Color.primary.opacity(dark ? 0.22 : 0.16), lineWidth: 1))
            .shadow(color: .black.opacity(dark ? 0.55 : 0.25), radius: 10, y: 3)
    }
}

public struct ScrollbackMapRecovery: Sendable {
    public let id: String
    let load: (@Sendable () -> WorktreeTimeline?)?

    public init(id: String, load: (@Sendable () -> WorktreeTimeline?)? = nil) {
        self.id = id
        self.load = load
    }

    public static func pairedCodex(_ agent: AgentSessionInfo?) -> Self? {
        guard let agent, agent.provider == "codex", let session = agent.sessionName else { return nil }
        return Self(id: session)
    }
}

/// @spec CONTEXT-38
/// One terminal pane's scrollback map: rebuilt from the timeline and the pane's
/// scrollback after a quiet second, only while the pane is visible. At the scrollback
/// limit new output evicts old rows without changing the total, so a cheap periodic
/// check of the oldest row triggers a rescan.
@MainActor
public final class ScrollbackMapModel: ObservableObject {
    @Published public private(set) var map: ScrollbackMap?
    @Published public private(set) var viewport = ScrollbackViewport.empty
    public private(set) var entries: [String: ScrollbackMapEntry] = [:]
    private weak var terminal: (any TerminalScrollback)?
    private var messages: [ScrollbackMap.Message] = []
    private var capturedEntries: [String: ScrollbackMapEntry] = [:]
    private var recovery: ScrollbackMapRecovery?
    /// Every view showing this map, such as a stage pane and its gallery tile.
    private var visibleHosts: Set<AnyHashable> = []
    private var isVisible: Bool { !visibleHosts.isEmpty }
    private var pending: Task<Void, Never>?
    private var evictionCheck: Task<Void, Never>?
    /// The oldest row when the current map was scanned.
    private var scannedFirstRow: String?
    private let debounce: Duration
    private let evictionCheckInterval: Duration

    public init(terminal: any TerminalScrollback, debounce: Duration = .seconds(1),
                evictionCheckInterval: Duration = .seconds(5)) {
        self.terminal = terminal
        self.debounce = debounce
        self.evictionCheckInterval = evictionCheckInterval
    }

    deinit {
        pending?.cancel()
        evictionCheck?.cancel()
    }

    public func update(timeline: WorktreeTimeline, recovery: ScrollbackMapRecovery? = nil) {
        let messages = ScrollbackMap.messages(in: timeline)
        guard messages != self.messages || recovery?.id != self.recovery?.id else { return }
        self.messages = messages
        capturedEntries = ScrollbackMapEntry.entries(in: timeline)
        if self.recovery?.id != recovery?.id { self.recovery = recovery }
        if messages.isEmpty, recovery == nil { map = nil; entries = [:]; stopEvictionCheck() }
        scheduleRebuild()
    }

    /// Scrollbar reports arrive for every scroll; only a size change rescans.
    public func update(viewport: ScrollbackViewport) {
        guard viewport != self.viewport else { return }
        let resized = viewport.total != self.viewport.total
        self.viewport = viewport
        if resized { scheduleRebuild() }
    }

    public func terminalHistoryDidChange() { scheduleRebuild() }

    public func setVisible(_ visible: Bool) { setVisible(visible, for: "default") }

    /// The map keeps scanning while any host shows it.
    public func setVisible(_ visible: Bool, for host: AnyHashable) {
        let wasVisible = isVisible
        if visible { visibleHosts.insert(host) } else { visibleHosts.remove(host) }
        guard isVisible != wasVisible else { return }
        if isVisible { scheduleRebuild() } else { pending?.cancel(); pending = nil; stopEvictionCheck() }
    }

    public func scroll(toRow row: Int) {
        terminal?.scroll(toRow: row)
    }

    /// Each change restarts the wait, so streaming output scans once it settles.
    private func scheduleRebuild() {
        pending?.cancel()
        pending = nil
        guard isVisible, !messages.isEmpty || recovery != nil, terminal != nil else { return }
        let debounce = debounce
        pending = Task { [weak self] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled, let self, let terminal = self.terminal else { return }
            let firstRow = terminal.firstRowText()
            let snapshot = terminal.scrollbackRows(limit: ScrollbackMap.readLimit)
            let messages = self.messages, recovery = self.recovery, capturedEntries = self.capturedEntries
            let (map, entries) = await Task.detached(priority: .userInitiated) { () -> (ScrollbackMap?, [String: ScrollbackMapEntry]) in
                guard let snapshot else { return (nil, [:]) }
                let captured = ScrollbackMap.locate(messages, in: snapshot)
                guard let recovery else { return (captured, capturedEntries) }
                let timeline = recovery.load?()
                let saved = timeline.map(ScrollbackMap.messages(in:)) ?? []
                var entries = capturedEntries.merging(timeline.map(ScrollbackMapEntry.entries(in:)) ?? [:]) { captured, _ in captured }
                let base = captured.marks.isEmpty ? ScrollbackMap.locate(saved, in: snapshot) : captured
                let savedInputs = ScrollbackMap.codexInputMarks(saved, in: snapshot)
                let capturedInputs = ScrollbackMap.codexInputMarks(messages, in: snapshot)
                let savedIDs = Set(savedInputs.map(\.eventID))
                let confirmed = savedInputs + capturedInputs.filter { !savedIDs.contains($0.eventID) }
                let confirmedTexts = Set(confirmed.compactMap { entries[$0.eventID]?.text })
                var marksByRow: [Int: ScrollbackMap.Mark] = [:]
                for mark in base.marks {
                    if mark.kind == .input, let text = entries[mark.eventID]?.text, confirmedTexts.contains(text) { continue }
                    marksByRow[mark.row] = mark
                }
                // Keep the captured event ID when both sources describe the same prompt row.
                for mark in confirmed { marksByRow[mark.row] = mark }
                if recovery.load == nil {
                    for (row, text) in ScrollbackMap.renderedCodexInputs(in: snapshot) where marksByRow[row]?.kind != .input {
                        let id = "codex-rendered:\(row)"
                        marksByRow[row] = .init(row: row, kind: .input, eventID: id)
                        entries[id] = .init(kind: .input, text: text, timestamp: nil, sender: nil)
                    }
                }
                return (ScrollbackMap(totalRows: snapshot.totalRows, marks: Array(marksByRow.values)), entries)
            }.value
            guard !Task.isCancelled else { return }
            let userCount = map?.marks.count { $0.kind == .input } ?? 0
            scrollbackLog.debug("Scan read \(snapshot?.rows.count ?? 0) rows and found \(userCount) user marks among \(map?.marks.count ?? 0) total.")
            self.entries = entries
            self.map = map
            self.scannedFirstRow = firstRow
            self.pending = nil
            self.startEvictionCheck()
        }
    }

    /// Reads one row per interval, never the full scan, and rescans when it moved.
    private func startEvictionCheck() {
        guard evictionCheck == nil else { return }
        let interval = evictionCheckInterval
        evictionCheck = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                // A pending scan records the row itself; hiding the pane cancels this loop.
                guard self.pending == nil, let terminal = self.terminal else { continue }
                let first = terminal.firstRowText()
                if first != self.scannedFirstRow || (self.map == nil && first != nil) { self.scheduleRebuild() }
            }
        }
    }

    private func stopEvictionCheck() {
        evictionCheck?.cancel()
        evictionCheck = nil
    }
}

/// Keeps a pane's map current and shows the overlay once it has marks.
public struct ScrollbackMapOverlayHost: View {
    @ObservedObject var model: ScrollbackMapModel
    let timeline: WorktreeTimeline
    let isVisible: Bool
    private let terminalTheme: GhosttyThemeColors?
    let recovery: ScrollbackMapRecovery?
    private let showSavedMessages: (() -> Void)?
    private let loadEarlier: (() -> Void)?
    var gists: PeerMessageGistProvider = .shared
    private let previewOverhang: CGFloat
    private let previewWidth: CGFloat?
    /// A gallery tile's rail reports the activated message's event ID; the
    /// gallery stages the agent and reveals it there (CONTEXT-57.15).
    let onJump: ((String) -> Void)?
    private let forge: [ForgeEvent]
    @State private var hostID = UUID()
    /// Derived once per parent update, not on every viewport report that redraws this body.
    private let messages: [ScrollbackMap.Message]

    public init(model: ScrollbackMapModel, timeline: WorktreeTimeline, terminalTheme: GhosttyThemeColors? = nil, isVisible: Bool = true,
                recovery: ScrollbackMapRecovery? = nil, loadEarlier: (() -> Void)? = nil,
                showSavedMessages: (() -> Void)? = nil, gists: PeerMessageGistProvider = .shared,
                previewOverhang: CGFloat = 0, previewWidth: CGFloat? = nil, forge: [ForgeEvent] = [],
                onJump: ((String) -> Void)? = nil) {
        self.forge = forge
        self.showSavedMessages = showSavedMessages
        self.previewOverhang = previewOverhang
        self.previewWidth = previewWidth
        self.onJump = onJump
        self.model = model; self.timeline = timeline; self.isVisible = isVisible; self.gists = gists
        self.recovery = recovery
        self.terminalTheme = terminalTheme
        self.loadEarlier = loadEarlier
        self.messages = ScrollbackMap.messages(in: timeline)
    }

    var earlierHistoryAction: (() -> Void)? {
        isVisible && model.map?.marks.isEmpty == true ? loadEarlier : nil
    }

    private func historyButton(_ label: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.callout)
                .padding(5)
                .background(.regularMaterial, in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    public var body: some View {
        GeometryReader { geometry in
            VStack(alignment: .trailing, spacing: 0) {
                if isVisible, let showSavedMessages {
                    historyButton("Earlier messages", icon: "clock", action: showSavedMessages)
                }
                if let map = model.map, !map.marks.isEmpty {
                    ScrollbackMapOverlay(map: map, viewport: model.viewport, entries: model.entries, gists: gists,
                                         availableHeight: max(0, geometry.size.height - (showSavedMessages == nil ? 0 : 44)), availableWidth: previewWidth ?? geometry.size.width,
                                         previewOverhang: previewOverhang,
                                         // A tile's rail is short: spread out its recent history.
                                         scale: onJump == nil ? .linear : .recent,
                                         jump: onJump, scroll: { model.scroll(toRow: $0) })
                        .forge(forge)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .onAppear {
                            let userCount = map.marks.count { $0.kind == .input }
                            scrollbackLog.debug("Showing rail with \(userCount) user marks among \(map.marks.count) total. Codex recovery: \(recovery != nil).")
                        }
                } else if showSavedMessages == nil, let load = earlierHistoryAction {
                    historyButton("Load earlier messages", icon: "clock.arrow.circlepath", action: load)
                }
            }
            // A fixed width: a rail wider than its slot, as the phone's is on a tile, spills inward.
            .frame(width: geometry.size.width, alignment: .trailing)
        }
        .transformEnvironment(\.colorScheme) { scheme in
            if let terminalTheme { scheme = terminalTheme.isDark ? .dark : .light }
        }
        .onAppear {
            model.update(timeline: timeline, recovery: recovery)
            model.setVisible(isVisible, for: hostID)
        }
        .onDisappear { model.setVisible(false, for: hostID) }
        .onChange(of: messages) { _, _ in model.update(timeline: timeline, recovery: recovery) }
        .onChange(of: recovery?.id) { _, _ in model.update(timeline: timeline, recovery: recovery) }
        .onChange(of: isVisible) { _, visible in model.setVisible(visible, for: hostID) }
    }
}

#if os(macOS)
public extension View {
    /// Keep the gutter outside the terminal grid even before the first scrollback scan finishes.
    @MainActor
    func macScrollbackMapGutter(timeline: WorktreeTimeline?, model: ScrollbackMapModel,
                                background: Color, topInset: CGFloat, recovery: ScrollbackMapRecovery? = nil,
                                forge: [ForgeEvent] = []) -> some View {
        padding(.trailing, timeline == nil ? 0 : ScrollbackMapLayout.macGutterWidth)
            .background(alignment: .trailing) {
                if timeline != nil {
                    background.frame(width: ScrollbackMapLayout.macGutterWidth).allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topTrailing) {
                if let timeline {
                    ScrollbackMapOverlayHost(model: model, timeline: timeline, recovery: recovery, forge: forge)
                        .padding(.vertical, ScrollbackMapLayout.stripInset.top)
                        .padding(.top, topInset)
                }
            }
    }
}
#endif

/// Activates the message VoiceOver is on, for a tile rail whose adjustments only move between messages.
private struct ScrollbackMapJumpAction: ViewModifier {
    let jump: ((String) -> Void)?
    let eventID: String?

    func body(content: Content) -> some View {
        if let jump {
            content.accessibilityAction(named: "Show message") { if let eventID { jump(eventID) } }
        } else {
            content
        }
    }
}

/// Whether a rail is being hovered or scrubbed, so a gallery can draw that
/// tile above its neighbours and keep its spilling preview cards reachable.
public enum ScrollbackMapActive: PreferenceKey {
    public static let defaultValue = false
    public static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}
