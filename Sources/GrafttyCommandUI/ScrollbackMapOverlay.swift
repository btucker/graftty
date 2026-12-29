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
    /// Rows at the top that lie behind floating controls, where a message would be hard to read.
    public let coveredRows: Int
    public init(offset: Int, length: Int, total: Int, coveredRows: Int = 0) {
        self.offset = offset; self.length = length; self.total = total; self.coveredRows = coveredRows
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
    static let macStripWidth: CGFloat = 9
    static let macLensWidth: CGFloat = 26
    private static let focusRadius: CGFloat = 48
    public static let stripInset = EdgeInsets(top: 6, leading: 7, bottom: 6, trailing: 7)
    public static let mergeDistance: CGFloat = 3
    public static let markHeight: CGFloat = 3
    public static let minimumViewportHeight: CGFloat = 4
    /// How close a click must land to a mark to jump to it rather than scrub.
    public static let tapTolerance: CGFloat = 6
    /// A finger lands less exactly than a pointer.
    static let touchTolerance: CGFloat = 10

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

    public let height: CGFloat
    public let totalRows: Int
    var cardHeight: CGFloat { height + Self.stripInset.top + Self.stripInset.bottom }

    public init(height: CGFloat = ScrollbackMapLayout.stripHeight, totalRows: Int) {
        self.height = height
        self.totalRows = max(1, totalRows)
    }

    /// Rows can grow past the last scan, so the live viewport total wins when larger.
    public init(height: CGFloat = ScrollbackMapLayout.stripHeight, map: ScrollbackMap, viewport: ScrollbackViewport) {
        self.init(height: height, totalRows: max(map.totalRows, viewport.total))
    }

    public func y(forRow row: Int) -> CGFloat {
        CGFloat(min(max(row, 0), totalRows)) / CGFloat(totalRows) * height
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

    public func tapTarget(in map: ScrollbackMap, atY y: CGFloat, tolerance: CGFloat = tapTolerance,
                          isIncoming: (String) -> Bool = { _ in false }) -> ScrollbackMap.Mark? {
        target(in: map, atY: y, tolerance: tolerance, isIncoming: isIncoming)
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
    /// Pull request landmarks, drawn as lines across the strip (CONTEXT-95).
    var forge: [ForgeEvent] = []
    private let availableHeight: CGFloat
    private let availableWidth: CGFloat
    private let accessibilityHintText: String
    private let accessibilityIdentifierText: String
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
    @State private var previewCards: [String: CGRect] = [:]
    #endif
    @State private var rail = ScrollbackRailInteraction.closed
    @State private var accessibilityMark: String?
    @State private var responseGist: (entry: ScrollbackMapEntry, gist: PeerMessageGist)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.scrollbackRailAcceptsTouches) private var acceptsTouches

    public init(map: ScrollbackMap, viewport: ScrollbackViewport, entries: [String: ScrollbackMapEntry],
                gists: PeerMessageGistProvider = .shared, availableHeight: CGFloat = ScrollbackMapLayout.cardSize.height,
                availableWidth: CGFloat = 360,
                accessibilityHint: String = "Swipe up or down to move between messages in the terminal",
                accessibilityIdentifier: String = "terminal.scrollbackMap",
                scroll: @escaping (Int) -> Void) {
        self.init(map: map, viewport: viewport, entries: entries, gists: gists, availableHeight: availableHeight,
                  availableWidth: availableWidth, focusY: nil,
                  accessibilityHint: accessibilityHint, accessibilityIdentifier: accessibilityIdentifier,
                  scroll: scroll)
    }

    func forge(_ events: [ForgeEvent]) -> ScrollbackMapOverlay {
        var copy = self
        copy.forge = events
        return copy
    }

    /// `focusY` starts the overlay mid-scrub, for rendering tests.
    init(map: ScrollbackMap, viewport: ScrollbackViewport, entries: [String: ScrollbackMapEntry],
         gists: PeerMessageGistProvider, availableHeight: CGFloat = ScrollbackMapLayout.cardSize.height,
         availableWidth: CGFloat = 360,
         focusY: CGFloat?,
         accessibilityHint: String = "Swipe up or down to move between messages in the terminal",
         accessibilityIdentifier: String = "terminal.scrollbackMap",
         scroll: @escaping (Int) -> Void) {
        self.map = map; self.viewport = viewport; self.entries = entries; self.gists = gists; self.scroll = scroll
        self.availableHeight = availableHeight
        self.availableWidth = availableWidth
        self.accessibilityHintText = accessibilityHint
        self.accessibilityIdentifierText = accessibilityIdentifier
        _rail = State(initialValue: focusY.map { .scrubbing($0 + ScrollbackMapLayout.stripInset.top) } ?? .closed)
    }

    private var interactionY: CGFloat? { rail.focusY ?? hover }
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
        return ScrollbackMapLayout(height: max(0, cardHeight - inset.top - inset.bottom), map: map, viewport: viewport)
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
                .accessibilityHint(accessibilityHintText)
                .accessibilityAdjustableAction { direction in
                    let forward = direction == .increment
                    guard let mark = ScrollbackMapLayout.adjacentMark(in: map, from: accessibilityMark, forward: forward) else { return }
                    accessibilityMark = mark.eventID
                    reveal(mark.row)
                }
                .accessibilityIdentifier(accessibilityIdentifierText)
                // On the map and its cards separately: around both, the map's element would cover the cards.
                #if !os(macOS)
                .accessibilityAction(.escape) { rail = .closed }
                #endif
                .overlay(alignment: .topTrailing) {
                    if let interactionY {
                        previews(layout: layout, focused: mark, focusY: interactionY)
                            #if !os(macOS)
                            .accessibilityAction(.escape) { rail = .closed }
                            #endif
                    }
                }
                #if os(macOS)
                .onPreferenceChange(ScrollbackPreviewArea.self) { previewArea = $0 }
                .onPreferenceChange(ScrollbackPreviewRows.self) { previewRows = $0 }
                #else
                .onPreferenceChange(ScrollbackPreviewCards.self) { previewCards = $0 }
                .onChange(of: scenePhase) { _, phase in if phase != .active { rail = .closed } }
                .onChange(of: acceptsTouches) { _, accepts in if !accepts { rail = .closed } }
                .onDisappear { rail = .closed }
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
            let previews = layout.previewAnchors(in: map, focused: focused).compactMap { mark, y in
                entries[mark.eventID].map {
                    ScrollbackMapPreview(id: mark.eventID, entry: $0, y: y + ScrollbackMapLayout.stripInset.top)
                }
            }
            let groups = ScrollbackMapPreviewGroup.group(previews, maximumGap: maximumGap, maximumSpan: maximumSpan)
            ScrollbackMapPreviews(groups: groups, height: availableHeight, cardWidth: cardWidth,
                                  gap: gap, railCenter: railCenter, focusY: focusY, maximumShift: maximumShift,
                                  focusedID: focused?.eventID, windowID: wheelFocus ?? railMark(in: layout)?.eventID,
                                  onWheel: { wheel(delta: $0, precise: $1, layout: layout) },
                                  responseGist: responseGist, onSelect: choose)
        }
    }

    private func choose(_ id: String) {
        if let row = map.row(for: id) { reveal(row) }
        #if !os(macOS)
        rail = .closed
        #endif
    }

    private func inputCard(layout: ScrollbackMapLayout, previewedMark: ScrollbackMap.Mark?) -> some View {
        #if os(macOS)
        let content = strip(layout: layout, width: ScrollbackMapLayout.macStripWidth,
                            maximumMarkWidth: ScrollbackMapLayout.macLensWidth,
                            muted: !isActive, growsInward: true, previewedMark: previewedMark)
            .frame(width: ScrollbackMapLayout.macGutterWidth)
        return ScrollbackMapPointerInput(content: AnyView(content),
            previewArea: previewArea, previewRows: previewRows,
            onHover: { hover = $0; cardFocus = nil; wheelFocus = nil },
            onHoverRow: { if cardFocus != $0 { cardFocus = $0; wheelFocus = nil } },
            onWheel: { wheel(delta: $0, precise: $1, layout: layout) },
            onScrub: { rail = $0.map { .scrubbing($0) } ?? .closed },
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
        #if !os(macOS)
        .allowsHitTesting(false)
        .background {
            ScrollbackMapTouchInput(isOpen: isActive, cards: previewCards, onEvent: { event in
                // The first tap only opens the map, so a stray one never moves the page.
                if case .tap(let y) = event, case .browsing = rail, let mark = touchedMark(at: y, layout: layout) {
                    choose(mark.eventID)
                } else if let y = rail.handle(event) {
                    drag(at: y, layout: layout)
                }
            }, onChoose: choose, onHover: { hover = $0 })
        }
        #endif
    }

    #if !os(macOS)
    private func touchedMark(at y: CGFloat, layout: ScrollbackMapLayout) -> ScrollbackMap.Mark? {
        let stripY = ScrollbackMapLayout.stripY(forCardY: y, height: layout.height)
        return layout.tapTarget(in: map, atY: stripY, tolerance: ScrollbackMapLayout.touchTolerance) {
            entries[$0]?.isIncomingPeer == true
        }
    }
    #endif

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

    /// Puts a message's row just below anything floating over the terminal.
    func reveal(_ row: Int) { scroll(max(0, row - viewport.coveredRows)) }

    /// A live scrub scrolls the terminal.
    private func drag(at cardY: CGFloat, layout: ScrollbackMapLayout) {
        let y = ScrollbackMapLayout.stripY(forCardY: cardY, height: layout.height)
        scroll(layout.scrubTopRow(atY: y, viewportLength: viewport.length))
    }

    func finishDrag(at cardY: CGFloat, layout: ScrollbackMapLayout) { drag(at: cardY, layout: layout) }

    func click(at cardY: CGFloat, layout: ScrollbackMapLayout) {
        // The wheel moved the focus off the pointer's own message: go where the focus is (CONTEXT-57.18).
        if let mark = wheelFocus.flatMap({ id in map.marks.first { $0.eventID == id } }) {
            scroll(mark.row)
            return
        }
        let y = ScrollbackMapLayout.stripY(forCardY: cardY, height: layout.height)
        let target = layout.tapTarget(in: map, atY: y) { entries[$0]?.isIncomingPeer == true }
        scroll(target?.row ?? layout.scrubTopRow(atY: y, viewportLength: viewport.length))
    }

    private var accessibilityValue: String {
        let mark = accessibilityMark.flatMap { id in map.marks.first { $0.eventID == id } }
            ?? map.nearestMark(toRow: viewport.offset + viewport.coveredRows)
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
    private enum OldestRow: Equatable, Sendable {
        case unknown
        case sampled(String?)
    }
    private enum EvictionExpectation: Equatable, Sendable {
        case none
        case sampledFirstRow(String?)
        case discardGeneration(UInt64)
    }
    private struct RecoveryCache: Sendable {
        let id: String
        let usedSavedBase: Bool
        let savedMessages: [ScrollbackMap.Message]
        let confirmedInputs: [ScrollbackMap.Mark]
        let renderedInputs: [(row: Int, text: String)]
    }
    private struct ScanCache: Sendable {
        let totalRows: Int
        let viewportLength: Int
        /// Rows strictly below `stableHistoryEnd` were outside the mutable active area
        /// during the last scan and remain unchanged during append-only growth.
        let stableHistoryEnd: Int
        let state: ScrollbackState?
        let firstRow: OldestRow
        let messages: [ScrollbackMap.Message]
        let baseMarks: [ScrollbackMap.Mark]
        let recovery: RecoveryCache?

        init(
            totalRows: Int,
            viewportLength: Int,
            state: ScrollbackState?,
            firstRow: OldestRow,
            messages: [ScrollbackMap.Message],
            baseMarks: [ScrollbackMap.Mark],
            recovery: RecoveryCache? = nil
        ) {
            self.totalRows = totalRows
            self.viewportLength = viewportLength
            self.stableHistoryEnd = viewportLength > 0 ? max(0, totalRows - viewportLength) : 0
            self.state = state?.withTotalRows(totalRows)
            self.firstRow = firstRow
            self.messages = messages
            self.baseMarks = baseMarks
            self.recovery = recovery
        }
    }
    private enum WorkerOutcome: Sendable {
        case completed(map: ScrollbackMap?, entries: [String: ScrollbackMapEntry], cache: ScanCache?)
        case requiresFullRescan
    }
    private var scannedFirstRow = OldestRow.unknown
    private var scanCache: ScanCache?
    private var needsFullRescan = false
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
        if self.recovery?.id != recovery?.id {
            self.recovery = recovery
            needsFullRescan = true
        }
        if messages.isEmpty, recovery == nil {
            map = nil
            entries = [:]
            scanCache = nil
            stopEvictionCheck()
        }
        scheduleRebuild()
    }

    /// Scrollbar reports arrive for every scroll; only a size change rescans.
    public func update(viewport: ScrollbackViewport) {
        guard viewport != self.viewport else { return }
        let resized = viewport.total != self.viewport.total || viewport.length != self.viewport.length
        self.viewport = viewport
        if resized { scheduleRebuild() }
    }

    public func terminalHistoryDidChange() {
        needsFullRescan = true
        scheduleRebuild()
    }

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
    private func scheduleRebuild(evictionExpectation: EvictionExpectation = .none) {
        pending?.cancel()
        pending = nil
        guard isVisible, !messages.isEmpty || recovery != nil, terminal != nil else { return }
        let debounce = debounce
        pending = Task { [weak self] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled, let self, let terminal = self.terminal else { return }
            let currentState = terminal.scrollbackState()
            let hasDiscardGeneration = currentState?.historyDiscardGeneration != nil
            if case .discardGeneration(let expected) = evictionExpectation,
               currentState?.historyDiscardGeneration != expected {
                // Eviction is still streaming; wait for the next check to settle (CONTEXT-38.1).
                self.scanCache = nil
                self.needsFullRescan = true
                self.pending = nil
                return
            }
            let firstRow: OldestRow
            if hasDiscardGeneration {
                firstRow = .unknown
            } else {
                let sampled = terminal.firstRowText()
                if case .sampledFirstRow(let expected) = evictionExpectation, sampled != expected {
                    // Eviction moved the marks, even if the next oldest row has the original text.
                    self.scannedFirstRow = .unknown
                    self.scanCache = nil
                    self.needsFullRescan = true
                    self.pending = nil
                    return
                }
                firstRow = .sampled(sampled)
            }

            let currentTotal = currentState?.totalRows ?? self.viewport.total
            let currentViewportLength = currentState?.viewportLength ?? self.viewport.length
            let reusableCache: ScanCache? = {
                guard !self.needsFullRescan, let cache = self.scanCache, self.map != nil,
                      cache.recovery?.id == self.recovery?.id,
                      self.messages.starts(with: cache.messages) else { return nil }
                if let currentState, let cachedState = cache.state {
                    guard currentState.isAppendOnlyContinuation(of: cachedState) else { return nil }
                    if currentState.historyDiscardGeneration == nil, firstRow != cache.firstRow {
                        return nil
                    }
                    return cache
                }
                guard currentViewportLength > 0,
                      currentViewportLength == cache.viewportLength,
                      currentTotal >= cache.totalRows,
                      firstRow == cache.firstRow else { return nil }
                return cache
            }()

            let messages = self.messages, recovery = self.recovery, capturedEntries = self.capturedEntries
            // `reusableCache` already verified `messages.starts(with: cache.messages)`.
            let messagesUnchanged = reusableCache.map { messages.count == $0.messages.count } ?? false

            // Fast path 1: nothing changed since the last scan (e.g. tab visibility toggle).
            if let cache = reusableCache,
               currentTotal == cache.totalRows,
               messagesUnchanged,
               recovery?.load == nil {
                self.pending = nil
                self.startEvictionCheck()
                return
            }

            // Decide whether to scan incrementally from a tail boundary or run a full scan.
            let incrementalPlan: (fromRow: Int, cache: ScanCache)? = {
                guard let cache = reusableCache else { return nil }
                // When recovery is active and captured messages changed, run a full scan so
                // captured timeline events can supersede earlier rendered/saved marks.
                if recovery != nil && !messagesUnchanged { return nil }
                let windowFirst = max(0, currentTotal - ScrollbackMap.readLimit)
                if messagesUnchanged {
                    let overlap = recovery == nil ? 8 : max(32, currentViewportLength)
                    let scanStart = max(windowFirst, max(0, cache.stableHistoryEnd - overlap))
                    guard scanStart > 0 else { return nil }
                    return (scanStart, cache)
                }
                // Timeline appended new messages (recovery == nil): new messages must appear
                // chronologically after the last previously located mark.
                guard let lastLocatedRow = cache.baseMarks.last?.row else { return nil }
                let boundary = lastLocatedRow < cache.stableHistoryEnd
                    ? lastLocatedRow + 1
                    : max(0, cache.stableHistoryEnd - 8)
                let scanStart = max(windowFirst, boundary)
                guard scanStart > 0 else { return nil }
                return (scanStart, cache)
            }()

            // Fast path 2: pure output append where every message is already locked in immutable history.
            if let plan = incrementalPlan,
               recovery == nil,
               messagesUnchanged {
                let (lockedBase, tailMessages) = Self.splitLockedMarks(
                    from: plan.cache.baseMarks,
                    before: plan.fromRow,
                    in: messages
                )
                if tailMessages.isEmpty {
                    let updatedMap = ScrollbackMap(totalRows: currentTotal, marks: lockedBase)
                    self.map = updatedMap
                    self.entries = capturedEntries
                    self.scannedFirstRow = firstRow
                    self.needsFullRescan = false
                    self.scanCache = ScanCache(
                        totalRows: currentTotal,
                        viewportLength: currentViewportLength,
                        state: currentState,
                        firstRow: firstRow,
                        messages: messages,
                        baseMarks: lockedBase
                    )
                    self.pending = nil
                    self.startEvictionCheck()
                    return
                }
            }

            let fromRow = incrementalPlan?.fromRow ?? 0
            let decode = fromRow > 0
                ? terminal.captureScrollback(fromRow: fromRow, limit: ScrollbackMap.readLimit)
                : terminal.captureScrollback(limit: ScrollbackMap.readLimit)
            let postCaptureState = terminal.scrollbackState()
            if incrementalPlan != nil,
               let preState = currentState,
               let postCaptureState,
               !postCaptureState.isAppendOnlyContinuation(of: preState) {
                self.needsFullRescan = true
                self.scanCache = nil
                self.pending = nil
                self.scheduleRebuild()
                return
            }
            let capturedState = postCaptureState ?? currentState
            let worker = Task.detached(priority: .userInitiated) { () -> WorkerOutcome in
                guard !Task.isCancelled, let snapshot = decode(), !Task.isCancelled else {
                    return .completed(map: nil, entries: [:], cache: nil)
                }
                if let plan = incrementalPlan, snapshot.firstRow >= plan.fromRow {
                    return Self.mergeIncremental(
                        snapshot: snapshot,
                        cache: plan.cache,
                        messages: messages,
                        recovery: recovery,
                        capturedEntries: capturedEntries,
                        viewportLength: currentViewportLength,
                        state: capturedState,
                        firstRow: firstRow
                    )
                }
                return Self.buildFull(
                    snapshot: snapshot,
                    messages: messages,
                    recovery: recovery,
                    capturedEntries: capturedEntries,
                    viewportLength: currentViewportLength,
                    state: capturedState,
                    firstRow: firstRow
                )
            }
            let outcome = await withTaskCancellationHandler {
                await worker.value
            } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            switch outcome {
            case .requiresFullRescan:
                self.needsFullRescan = true
                self.scanCache = nil
                self.pending = nil
                self.scheduleRebuild()
            case .completed(let map, let entries, let cache):
                let userCount = map?.marks.count { $0.kind == .input } ?? 0
                scrollbackLog.debug("Scan found \(userCount) user marks among \(map?.marks.count ?? 0) total.")
                if let map {
                    self.entries = entries
                    self.map = map
                    self.scanCache = cache
                    self.scannedFirstRow = firstRow
                    self.needsFullRescan = false
                } else {
                    self.scanCache = nil
                    self.scannedFirstRow = firstRow
                    self.needsFullRescan = true
                    if self.map == nil { self.entries = [:] }
                }
                self.pending = nil
                self.startEvictionCheck()
            }
        }
    }

    nonisolated private static func splitLockedMarks(
        from marks: [ScrollbackMap.Mark],
        before cut: Int,
        in source: [ScrollbackMap.Message]
    ) -> (locked: [ScrollbackMap.Mark], tailMessages: [ScrollbackMap.Message]) {
        let locked = marks.filter { $0.row < cut }
        let lastLockedIndex = locked.last.flatMap { mark in
            source.lastIndex { $0.eventID == mark.eventID }
        } ?? -1
        let tailMessages = lastLockedIndex + 1 < source.count
            ? Array(source[(lastLockedIndex + 1)...])
            : []
        return (locked, tailMessages)
    }

    nonisolated private static func mergeCodexInputs(
        saved: [ScrollbackMap.Message],
        captured: [ScrollbackMap.Message],
        in scan: inout ScrollbackMap.Scan,
        excluding lockedIDs: Set<String> = []
    ) -> [ScrollbackMap.Mark] {
        let savedCandidates = lockedIDs.isEmpty ? saved : saved.filter { !lockedIDs.contains($0.eventID) }
        let capturedCandidates = lockedIDs.isEmpty ? captured : captured.filter { !lockedIDs.contains($0.eventID) }
        let savedInputs = savedCandidates.isEmpty ? [] : scan.codexInputMarks(savedCandidates)
        let capturedInputs = capturedCandidates.isEmpty ? [] : scan.codexInputMarks(capturedCandidates)
        guard !savedInputs.isEmpty else { return capturedInputs }
        guard !capturedInputs.isEmpty else { return savedInputs }
        let savedIDs = Set(savedInputs.map(\.eventID))
        return savedInputs + capturedInputs.filter { !savedIDs.contains($0.eventID) }
    }

    nonisolated private static func buildFull(
        snapshot: ScrollbackRows,
        messages: [ScrollbackMap.Message],
        recovery: ScrollbackMapRecovery?,
        capturedEntries: [String: ScrollbackMapEntry],
        viewportLength: Int,
        state: ScrollbackState?,
        firstRow: OldestRow
    ) -> WorkerOutcome {
        var scan = ScrollbackMap.Scan(snapshot)
        let captured = scan.locate(messages)
        guard let recovery, !Task.isCancelled else {
            let cache = ScanCache(
                totalRows: snapshot.totalRows,
                viewportLength: viewportLength,
                state: state,
                firstRow: firstRow,
                messages: messages,
                baseMarks: captured.marks
            )
            return .completed(map: captured, entries: capturedEntries, cache: cache)
        }
        let timeline = recovery.load?()
        let saved = timeline.map(ScrollbackMap.messages(in:)) ?? []
        let mergedEntries = timeline.map {
            capturedEntries.merging(ScrollbackMapEntry.entries(in: $0)) { captured, _ in captured }
        } ?? capturedEntries
        let usedSavedBase = captured.marks.isEmpty
        let base = usedSavedBase ? scan.locate(saved) : captured
        let confirmed = mergeCodexInputs(saved: saved, captured: messages, in: &scan)
        let rendered = recovery.load == nil ? ScrollbackMap.renderedCodexInputs(in: snapshot) : []
        let (map, entries) = assembleRecoveredMap(
            totalRows: snapshot.totalRows,
            baseMarks: base.marks,
            confirmedInputs: confirmed,
            renderedInputs: rendered,
            baseEntries: mergedEntries
        )
        let cache = ScanCache(
            totalRows: snapshot.totalRows,
            viewportLength: viewportLength,
            state: state,
            firstRow: firstRow,
            messages: messages,
            baseMarks: base.marks,
            recovery: RecoveryCache(
                id: recovery.id,
                usedSavedBase: usedSavedBase,
                savedMessages: saved,
                confirmedInputs: confirmed,
                renderedInputs: rendered
            )
        )
        return .completed(map: map, entries: entries, cache: cache)
    }

    nonisolated private static func mergeIncremental(
        snapshot: ScrollbackRows,
        cache: ScanCache,
        messages: [ScrollbackMap.Message],
        recovery: ScrollbackMapRecovery?,
        capturedEntries: [String: ScrollbackMapEntry],
        viewportLength: Int,
        state: ScrollbackState?,
        firstRow: OldestRow
    ) -> WorkerOutcome {
        let cut = snapshot.firstRow
        var scan = ScrollbackMap.Scan(snapshot)

        guard let recovery, let recoveryCache = cache.recovery else {
            let (lockedBase, tailMessages) = splitLockedMarks(from: cache.baseMarks, before: cut, in: messages)
            let tailMarks = tailMessages.isEmpty ? [] : scan.locate(tailMessages).marks
            let combinedBase = lockedBase + tailMarks
            let map = ScrollbackMap(totalRows: snapshot.totalRows, marks: combinedBase)
            let newCache = ScanCache(
                totalRows: snapshot.totalRows,
                viewportLength: viewportLength,
                state: state,
                firstRow: firstRow,
                messages: messages,
                baseMarks: combinedBase
            )
            return .completed(map: map, entries: capturedEntries, cache: newCache)
        }

        let timeline = recovery.load?()
        let saved = timeline.map(ScrollbackMap.messages(in:)) ?? []
        if recovery.load != nil, saved != recoveryCache.savedMessages {
            // A local Codex saved transcript gained or reordered messages; rescan full history.
            return .requiresFullRescan
        }
        let mergedEntries = timeline.map {
            capturedEntries.merging(ScrollbackMapEntry.entries(in: $0)) { captured, _ in captured }
        } ?? capturedEntries

        let baseSource = recoveryCache.usedSavedBase ? saved : messages
        let (lockedBase, tailBaseMessages) = splitLockedMarks(from: cache.baseMarks, before: cut, in: baseSource)
        let tailBaseMarks = tailBaseMessages.isEmpty ? [] : scan.locate(tailBaseMessages).marks
        let combinedBase = lockedBase + tailBaseMarks

        let lockedConfirmed = recoveryCache.confirmedInputs.filter { $0.row < cut }
        let lockedConfirmedIDs = lockedConfirmed.isEmpty ? Set<String>() : Set(lockedConfirmed.map(\.eventID))
        let tailConfirmed = mergeCodexInputs(
            saved: saved,
            captured: messages,
            in: &scan,
            excluding: lockedConfirmedIDs
        )
        let combinedConfirmed = lockedConfirmed + tailConfirmed

        let combinedRendered: [(row: Int, text: String)] = if recovery.load == nil {
            recoveryCache.renderedInputs.filter { $0.row < cut } + ScrollbackMap.renderedCodexInputs(in: snapshot)
        } else {
            []
        }

        let (map, entries) = assembleRecoveredMap(
            totalRows: snapshot.totalRows,
            baseMarks: combinedBase,
            confirmedInputs: combinedConfirmed,
            renderedInputs: combinedRendered,
            baseEntries: mergedEntries
        )
        let newCache = ScanCache(
            totalRows: snapshot.totalRows,
            viewportLength: viewportLength,
            state: state,
            firstRow: firstRow,
            messages: messages,
            baseMarks: combinedBase,
            recovery: RecoveryCache(
                id: recovery.id,
                usedSavedBase: recoveryCache.usedSavedBase,
                savedMessages: saved,
                confirmedInputs: combinedConfirmed,
                renderedInputs: combinedRendered
            )
        )
        return .completed(map: map, entries: entries, cache: newCache)
    }

    nonisolated private static func assembleRecoveredMap(
        totalRows: Int,
        baseMarks: [ScrollbackMap.Mark],
        confirmedInputs: [ScrollbackMap.Mark],
        renderedInputs: [(row: Int, text: String)],
        baseEntries: [String: ScrollbackMapEntry]
    ) -> (ScrollbackMap, [String: ScrollbackMapEntry]) {
        var entries = baseEntries
        let confirmedTexts = Set(confirmedInputs.compactMap { entries[$0.eventID]?.text })
        var marksByRow: [Int: ScrollbackMap.Mark] = [:]
        for mark in baseMarks {
            if mark.kind == .input, let text = entries[mark.eventID]?.text, confirmedTexts.contains(text) { continue }
            marksByRow[mark.row] = mark
        }
        // Keep the captured event ID when both sources describe the same prompt row.
        for mark in confirmedInputs { marksByRow[mark.row] = mark }
        for (row, text) in renderedInputs where marksByRow[row]?.kind != .input {
            let id = "codex-rendered:\(row)"
            marksByRow[row] = .init(row: row, kind: .input, eventID: id)
            entries[id] = .init(kind: .input, text: text, timestamp: nil, sender: nil)
        }
        return (ScrollbackMap(totalRows: totalRows, marks: Array(marksByRow.values)), entries)
    }

    /// Checks O(1) history state when available, falling back to sampling row 0 otherwise.
    private func startEvictionCheck() {
        guard evictionCheck == nil else { return }
        let interval = evictionCheckInterval
        evictionCheck = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                // A pending scan records the state itself; hiding the pane cancels this loop.
                guard self.pending == nil, let terminal = self.terminal else { continue }
                if let state = terminal.scrollbackState(), let discardGen = state.historyDiscardGeneration {
                    if let cachedState = self.scanCache?.state {
                        if state.historyDiscardGeneration != cachedState.historyDiscardGeneration {
                            self.needsFullRescan = true
                            self.scheduleRebuild(evictionExpectation: .discardGeneration(discardGen))
                        } else if !state.isAppendOnlyContinuation(of: cachedState) {
                            self.needsFullRescan = true
                            self.scheduleRebuild()
                        } else if state.totalRows != cachedState.totalRows {
                            self.scheduleRebuild()
                        }
                    } else if (self.map == nil || self.needsFullRescan) && state.totalRows > 0 {
                        self.scheduleRebuild(evictionExpectation: .discardGeneration(discardGen))
                    }
                } else {
                    let first = terminal.firstRowText()
                    if .sampled(first) != self.scannedFirstRow || (self.map == nil && first != nil) {
                        self.scheduleRebuild(evictionExpectation: .sampledFirstRow(first))
                    }
                }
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
    private let forge: [ForgeEvent]
    @State private var hostID = UUID()
    /// Derived once per parent update, not on every viewport report that redraws this body.
    private let messages: [ScrollbackMap.Message]

    public init(model: ScrollbackMapModel, timeline: WorktreeTimeline, terminalTheme: GhosttyThemeColors? = nil, isVisible: Bool = true,
                recovery: ScrollbackMapRecovery? = nil, loadEarlier: (() -> Void)? = nil,
                showSavedMessages: (() -> Void)? = nil, gists: PeerMessageGistProvider = .shared,
                forge: [ForgeEvent] = []) {
        self.forge = forge
        self.showSavedMessages = showSavedMessages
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
                                         availableHeight: max(0, geometry.size.height - (showSavedMessages == nil ? 0 : 44)), availableWidth: geometry.size.width,
                                         scroll: { model.scroll(toRow: $0) })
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
        macScrollbackGutter(enabled: timeline != nil, background: background, topInset: topInset) {
            if let timeline {
                ScrollbackMapOverlayHost(model: model, timeline: timeline, recovery: recovery, forge: forge)
            }
        }
    }
}

extension View {
    @MainActor
    func macScrollbackGutter<Overlay: View>(
        enabled: Bool,
        background: Color,
        topInset: CGFloat,
        @ViewBuilder overlay: () -> Overlay
    ) -> some View {
        padding(.trailing, enabled ? ScrollbackMapLayout.macGutterWidth : 0)
            .background(alignment: .trailing) {
                if enabled {
                    background.frame(width: ScrollbackMapLayout.macGutterWidth).allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topTrailing) {
                if enabled {
                    overlay()
                        .padding(.vertical, ScrollbackMapLayout.stripInset.top)
                        .padding(.top, topInset)
                }
            }
    }
}
#endif
