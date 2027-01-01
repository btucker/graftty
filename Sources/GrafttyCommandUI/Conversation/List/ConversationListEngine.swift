import GrafttyProtocol
import SwiftUI

/// The scroll view under the list.
@MainActor protocol ConversationListSurface: AnyObject {
    var viewport: CGRect { get }
    func setContentSize(_ size: CGSize)
    func move(to y: CGFloat)
    func add(_ cell: ConversationListCell)
    func startGliding()
    func stopGliding()
}

@MainActor protocol ConversationListControl: AnyObject {
    func scroll(to rowID: String, animated: Bool)
    /// The top edge comes to `offset` points below the row's top.
    func scroll(to rowID: String, offset: CGFloat, animated: Bool)
    func scrollToEnd(animated: Bool)
    var readingLine: (rowID: String, offset: CGFloat)? { get }
    var isFollowing: Bool { get }
    /// Nil when the row is not loaded.
    func distanceFromTop(of rowID: String) -> CGFloat?
}

struct ConversationListMotion {
    let duration: Double
    /// A longer way than this starts this far from its end.
    let longJump: CGFloat
}

/// Places the rows of a conversation itself. NSTableView averages the heights of rows it has
/// not asked about, and UICollectionView learns a height only once the row shows. Both move
/// the page under a reader. Here a row is measured before it comes into view, and the page
/// then moves by exactly what the row being read moved.
@MainActor final class ConversationListEngine: ConversationListControl {
    private struct Anchor { let id: String; let top: CGFloat }
    private struct Glide { let target: String; let offset: CGFloat; let distance: CGFloat; let start: Double; let isToEnd: Bool }
    private struct Shown { let cell: ConversationListCell; var part: ConversationPart }

    var render: (ConversationPart) -> AnyView = { _ in AnyView(EmptyView()) }
    var spokenText: (ConversationPart) -> String = { _ in "" }
    /// Called after the reader, and not arriving text, moved the page.
    var placeChanged: () -> Void = {}
    /// Called when other rows can be on screen, and the page is where it should be.
    var rowsShown: () -> Void = {}
    /// Nil when everything is loaded.
    var loadEarlier: (() -> Void)?
    var reduceMotion = false
    private(set) var isFollowing = true
    private(set) var parts: [ConversationPart] = []

    private unowned let surface: ConversationListSurface
    private let motion: ConversationListMotion
    private var index: [String: Int] = [:]
    private var heights: [String: CGFloat] = [:]
    private var measured: Set<String> = []
    private var placement = ConversationPlacement()
    private var shown: [String: Shown] = [:]
    private var spare: [ConversationListCell] = []
    private var size = CGSize.zero
    private var glide: Glide?
    /// Where to go once its row is loaded.
    private var wanted: (rowID: String, offset: CGFloat, animated: Bool)?
    private var isMoving = false
    private var bottomInset: CGFloat = 0
    /// Room that a smaller inset gave up, kept while the page needs it to stay where it is.
    private var slack: CGFloat = 0
    /// The first row when earlier rows were last asked for.
    private var askedAbove: String?
    /// The part someone just opened or closed something in. It may still grow.
    private var touchedID: String?

    private static let overscan: CGFloat = 300
    private static let mostSpareCells = 8

    init(surface: ConversationListSurface, motion: ConversationListMotion) {
        self.surface = surface
        self.motion = motion
    }

    // MARK: Content

    /// Pass the row someone just opened or closed as `holding`, and it stays where it is.
    func show(_ given: [ConversationPart], holding rowID: String? = nil) {
        var ids: Set<String> = []
        let new = given.filter { ids.insert($0.id).inserted }
        defer { restoreWhenPossible() }
        let held = rowID.flatMap(anchor(on:)) ?? anchor()
        for (old, part) in zip(parts, new) where old.id == part.id && old != part { measured.remove(part.id) }
        if parts.count != new.count || zip(parts, new).contains(where: { $0.id != $1.id }) {
            let known = Dictionary(parts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for part in new where known[part.id] != part { measured.remove(part.id) }
            index = Dictionary(uniqueKeysWithValues: new.enumerated().map { ($1.id, $0) })
            heights = heights.filter { index[$0.key] != nil }
        }
        parts = new
        if let rowID { isFollowing = false; touchedID = rowID }
        settle(keeping: held)
        if rowID != nil { noteWhetherAtEnd() }
    }

    /// For a change that can alter any row, such as the theme or the text size.
    func redrawAll() {
        let held = anchor()
        measured = []
        for (id, entry) in shown { entry.cell.show(render(entry.part), id: id) }
        settle(keeping: held)
    }

    func setBottomInset(_ inset: CGFloat) {
        guard inset != bottomInset else { return }
        let held = anchor()
        slack = isFollowing ? 0 : max(slack, bottomInset)
        bottomInset = inset
        followedHeight = -1
        settle(keeping: held)
    }

    func heightChanged(_ id: String, to height: CGFloat) {
        guard shown[id] != nil, measured.contains(id), abs((heights[id] ?? 0) - height.rounded(.up)) > 0.5 else { return }
        let isTouched = id == touchedID
        if isTouched { isFollowing = false }
        let held = isTouched ? anchor(on: id) : anchor()
        heights[id] = height.rounded(.up)
        settle(keeping: held)
        if isTouched { noteWhetherAtEnd() }
    }

    // MARK: Moving

    /// Called for every move or resize of the scroll view, whoever caused it.
    func viewportChanged() {
        guard !isMoving else { return }
        if surface.viewport.size != size { return resized() }
        touchedID = nil
        // A list without a size or rows also says that it moved.
        if size.width > 0, !parts.isEmpty { wanted = nil }
        readerTouched()
        trimSlack()
        noteWhetherAtEnd()
        settle(keeping: isFollowing ? nil : anchor())
        placeChanged()
    }

    func viewportResized() { if !isMoving, surface.viewport.size != size { resized() } }

    /// A finger on the page stops it, before it has moved.
    func readerTouched() {
        glide = nil
        surface.stopGliding()
    }

    private func resized() {
        guard surface.viewport.width > 0 else { return }
        let held = anchor()
        if surface.viewport.width != size.width { measured = [] }
        size = surface.viewport.size
        settle(keeping: held)
        restoreWhenPossible()
    }

    private var contentHeight: CGFloat { placement.height + max(bottomInset, slack) }
    private var endOffset: CGFloat { max(0, contentHeight - surface.viewport.height) }
    private func trimSlack() { slack = min(slack, max(0, surface.viewport.maxY - placement.height)) }
    private func noteWhetherAtEnd() { isFollowing = surface.viewport.minY >= endOffset - 1 }

    /// Takes the reader back once the row has loaded and the list has a size.
    func restore(rowID: String, offset: CGFloat) {
        wanted = (rowID, offset, false)
        restoreWhenPossible()
    }

    private func restoreWhenPossible() {
        guard let place = wanted, index[place.rowID] != nil, surface.viewport.width > 0 else { return }
        wanted = nil
        if place.animated { return scroll(to: place.rowID, offset: place.offset, animated: true) }
        isFollowing = false
        settle(keeping: .init(id: place.rowID, top: -place.offset))
        noteWhetherAtEnd()
    }

    var isGliding: Bool { glide != nil }

    func scroll(to rowID: String, animated: Bool) { scroll(to: rowID, offset: 0, animated: animated) }
    func scroll(to rowID: String, offset: CGFloat, animated: Bool) { scroll(to: rowID, offset: offset, animated: animated, now: CACurrentMediaTime()) }

    func scrollToEnd(animated: Bool) {
        guard let last = parts.indices.last, !isFollowing else { return placeChanged() }
        scroll(to: parts[last].id, offset: endOffset - placement.tops[last], animated: animated, isToEnd: true)
    }

    func scroll(to rowID: String, offset: CGFloat = 0, animated: Bool, now: Double = CACurrentMediaTime(), isToEnd: Bool = false) {
        guard let row = index[rowID] else {
            wanted = (rowID, offset, animated)
            return askForEarlierRows()
        }
        wanted = nil
        isFollowing = false
        // The ends of the page can keep the row from getting there.
        let target = min(max(0, placement.tops[row] + offset), endOffset)
        let away = surface.viewport.minY - target
        let distance = animated && !reduceMotion ? min(max(away, -motion.longJump), motion.longJump) : 0
        glide = distance != 0 ? .init(target: rowID, offset: offset, distance: distance, start: now, isToEnd: isToEnd) : nil
        settle(keeping: .init(id: rowID, top: -offset - distance))
        if glide == nil { surface.stopGliding(); arrive(isToEnd: isToEnd) } else { surface.startGliding() }
    }

    func scrollToStart() { if let first = parts.first { scroll(to: first.id, animated: true) } }

    func glide(now: Double) {
        guard let glide else { return surface.stopGliding() }
        let progress = min(1, max(0, (now - glide.start) / motion.duration))
        let left = glide.distance * pow(1 - progress, 3)
        settle(keeping: .init(id: glide.target, top: -glide.offset - left))
        if progress >= 1 {
            self.glide = nil
            surface.stopGliding()
            arrive(isToEnd: glide.isToEnd)
        }
    }

    private func arrive(isToEnd: Bool) {
        if isToEnd {
            // Rows measured on the way can have moved the end.
            isFollowing = true
            settle(keeping: nil)
        } else {
            noteWhetherAtEnd()
        }
        placeChanged()
    }

    func finishGlide() { if glide != nil { glide(now: .infinity) } }

    enum Key { case pageUp, pageDown, home, end }

    func press(_ key: Key) {
        readerTouched()
        let page = max(40, surface.viewport.height - bottomInset - 40)
        switch key {
        case .home: if let first = parts.first { scroll(to: first.id, animated: false) }
        case .end: isFollowing = true; settle(keeping: nil); placeChanged()
        case .pageUp, .pageDown:
            guard let held = anchor(evenWhenFollowing: true) else { return }
            isFollowing = false
            settle(keeping: .init(id: held.id, top: held.top + (key == .pageUp ? page : -page)))
            noteWhetherAtEnd()
            placeChanged()
        }
    }

    // MARK: Where the reader is

    var readingLine: (rowID: String, offset: CGFloat)? {
        guard let held = anchor(evenWhenFollowing: true), let part = index[held.id], let row = index[parts[part].place.rowID] else { return nil }
        return (parts[row].id, surface.viewport.minY - placement.tops[row])
    }

    private func anchor(evenWhenFollowing: Bool = false) -> Anchor? {
        if let glide, let row = index[glide.target] { return .init(id: glide.target, top: placement.tops[row] - surface.viewport.minY) }
        guard evenWhenFollowing || !isFollowing, placement.count == parts.count else { return nil }
        let top = surface.viewport.minY
        let visible = placement.rows(from: top, to: surface.viewport.maxY).filter { measured.contains(parts[$0].id) }
        // A row cut by the top edge can wrap anew above it. The first one whose top shows cannot move unseen.
        guard let row = visible.first(where: { placement.tops[$0] >= top && placement.tops[$0] < top + surface.viewport.height / 2 }) ?? visible.first
        else { return nil }
        return .init(id: parts[row].id, top: placement.tops[row] - top)
    }

    private func anchor(on rowID: String) -> Anchor? {
        index[rowID].map { .init(id: rowID, top: placement.tops[$0] - surface.viewport.minY) }
    }

    // MARK: Layout

    private func settle(keeping anchor: Anchor?) {
        size = surface.viewport.size
        guard size.width > 0 else { return }
        isMoving = true
        defer { isMoving = false }
        // Measuring can bring other rows into reach. Each pass measures at least one, so this ends.
        while true {
            placement.place(parts.lazy.map { self.heights[$0.id] ?? self.expectedHeight($0) })
            move(keeping: anchor)
            let unknown = nearRows.filter { !measured.contains(parts[$0].id) }
            if unknown.isEmpty { break }
            for row in unknown {
                heights[parts[row].id] = cell(for: parts[row]).height(width: size.width).rounded(.up)
                measured.insert(parts[row].id)
            }
        }
        if slack > 0 { trimSlack(); setContentSize() }
        tile()
        if wanted == nil, glide == nil { rowsShown() }
        askForEarlierRows()
    }

    private func askForEarlierRows() {
        guard !parts.isEmpty else { return }
        let isMissingRow = wanted.map { index[$0.rowID] == nil } ?? false
        guard surface.viewport.minY < surface.viewport.height || isMissingRow else { return askedAbove = nil }
        guard let loadEarlier else {
            if isMissingRow { wanted = nil }
            return
        }
        guard let first = parts.first?.id, first != askedAbove else { return }
        askedAbove = first
        loadEarlier()
    }

    private func setContentSize() {
        surface.setContentSize(.init(width: size.width, height: max(size.height, contentHeight)))
    }

    private var nearRows: Range<Int> {
        placement.rows(from: surface.viewport.minY - Self.overscan, to: surface.viewport.maxY + Self.overscan)
    }

    private func move(keeping anchor: Anchor?) {
        setContentSize()
        let current = surface.viewport.minY
        var target = current
        if let anchor, let row = index[anchor.id] {
            target = placement.tops[row] - anchor.top
            // A reader pulling past an edge is left alone while nothing moved.
            guard abs(target - current) > 0.01 else { return }
        } else if isFollowing, current < endOffset || placement.height != followedHeight {
            target = endOffset
            followedHeight = placement.height
        }
        target = min(max(0, target), endOffset)
        if abs(target - current) > 0.01 { surface.move(to: target) }
    }

    private var followedHeight: CGFloat = -1

    private func cell(for part: ConversationPart) -> ConversationListCell {
        if let entry = shown[part.id] {
            if entry.part != part {
                entry.cell.show(render(part), id: part.id)
                shown[part.id]!.part = part
            }
            return entry.cell
        }
        let cell = spare.popLast() ?? ConversationListCell()
        cell.heightChanged = { [weak self] in self?.heightChanged($0, to: $1) }
        cell.show(render(part), id: part.id)
        shown[part.id] = .init(cell: cell, part: part)
        return cell
    }

    private func tile() {
        let near = nearRows
        let wanted = Set(near.map { parts[$0].id })
        for (id, entry) in shown where !wanted.contains(id) {
            entry.cell.view.removeFromSuperview()
            shown[id] = nil
            if spare.count < Self.mostSpareCells { spare.append(entry.cell) }
        }
        for row in near {
            let cell = cell(for: parts[row]), frame = placement.frame(of: row, width: size.width)
            if cell.view.frame != frame { cell.view.frame = frame }
            if cell.view.superview == nil { surface.add(cell) }
        }
    }

    private func expectedHeight(_ part: ConversationPart) -> CGFloat {
        guard case .message(let record) = part.row.content, case .message(let message) = record.body else { return 40 }
        let perLine = max(20, min(size.width, 720) / 7)
        return (CGFloat(message.text.utf8.count) / perLine).rounded(.up) * 20 + 18
    }

    // MARK: For accessibility and tests

    /// Whether the reader can see any of the row now.
    func isOnScreen(_ rowID: String) -> Bool {
        placement.count == parts.count && !isCovered
            && placement.rows(from: surface.viewport.minY, to: surface.viewport.maxY - bottomInset).contains { parts[$0].place.rowID == rowID }
    }
    /// The rows whose end the reader can see.
    var seenRowIDs: [String] {
        guard placement.count == parts.count, !isCovered else { return [] }
        let end = surface.viewport.maxY - bottomInset
        return placement.rows(from: surface.viewport.minY, to: end).filter { parts[$0].place.isLast && placement.frame(of: $0, width: size.width).maxY <= end + 1 }
            .map { parts[$0].place.rowID }
    }
    func distanceFromTop(of rowID: String) -> CGFloat? { index[rowID].map { placement.tops[$0] - surface.viewport.minY } }
    private var isCovered: Bool { surface.viewport.height <= bottomInset }

    var shownIDs: [String] { shown.keys.sorted { index[$0]! < index[$1]! } }
    var keptCells: Int { shown.count + spare.count }
    func shownView(at row: Int) -> PlatformListView? { shown[parts[row].id]?.cell.view }
    func frame(at row: Int) -> CGRect { placement.frame(of: row, width: size.width) }
    func row(of view: PlatformListView) -> Int? { shown.first { $0.value.cell.view === view }.flatMap { index[$0.key] } }
    func cellFrame(_ id: String) -> CGRect? { shown[id]?.cell.view.frame }
    var cellBottomOfLastRow: CGFloat { placement.height }
    func topOfRow(_ id: String) -> CGFloat? { index[id].map { placement.tops[$0] } }

    func spokenText(at row: Int) -> String { spokenText(parts[row]) }
}
