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
    /// Called when a jump ends before it arrives.
    var jumpStopped: () -> Void = {}
    /// Called after new text moved the page that follows it.
    var followedText: () -> Void = {}
    /// Called once the page is where `restore` wanted it.
    var restored: () -> Void = {}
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
    /// The covered height when the reader was last at the end.
    private var insetAtEnd: CGFloat = 0
    var readBack: ConversationReadBack?
    /// Room that a smaller inset gave up, kept while the page needs it to stay where it is.
    private var slack: CGFloat = 0
    /// The first row when earlier rows were last asked for.
    private var askedAbove: String?
    /// The part someone just opened or closed something in. It may still grow.
    private(set) var touchedID: String?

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
        let held = rowID.flatMap(anchor(on:)) ?? anchor(among: ids)
        let followed = isFollowing && glide == nil && rowID == nil ? anchor(evenWhenFollowing: true, among: ids) : nil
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
        if let followed, let top = distanceFromTop(of: followed.id), abs(top - followed.top) > 0.5 { followedText() }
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
        // A list without a size or rows also says that it moved.
        guard size.width > 0, !parts.isEmpty else { return }
        readerTouched()
        trimSlack()
        noteWhetherAtEnd()
        settle(keeping: isFollowing ? nil : anchor())
        placeChanged()
    }

    func viewportResized() { if !isMoving, surface.viewport.size != size { resized() } }

    /// A finger on the page stops it, before it has moved.
    func readerTouched() {
        if !parts.isEmpty {
            if isJumping { jumpStopped() }
            wanted = nil
        }
        touchedID = nil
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
        guard let place = wanted, isPlaced, surface.viewport.width > 0, let found = find(place.rowID, offset: place.offset) else { return }
        wanted = nil
        if place.animated { return scroll(to: found.id, offset: found.offset, animated: true) }
        isFollowing = false
        settle(keeping: .init(id: found.id, top: -found.offset))
        noteWhetherAtEnd()
        restored()
    }

    /// Since someone noted the row, it can have folded into a steps line.
    private func find(_ rowID: String, offset: CGFloat) -> (id: String, offset: CGFloat)? {
        if index[rowID] != nil { return (rowID, offset) }
        return parts.first { $0.place.index == 0 && $0.row.shows(rowID) }.map { ($0.id, min(0, offset)) }
    }

    /// False while the list has rows that it could not place, because it has no width.
    private var isPlaced: Bool { placement.count == parts.count }

    var isGliding: Bool { glide != nil }
    /// Also while the row to go to is not loaded.
    var isJumping: Bool { glide != nil || wanted != nil }

    func scroll(to rowID: String, animated: Bool) { scroll(to: rowID, offset: 0, animated: animated) }
    func scroll(to rowID: String, offset: CGFloat, animated: Bool) { scroll(to: rowID, offset: offset, animated: animated, now: CACurrentMediaTime()) }

    func scrollToEnd(animated: Bool) {
        wanted = nil
        touchedID = nil
        if !isPlaced { isFollowing = true }
        guard let last = parts.indices.last, !isFollowing else { return placeChanged() }
        scroll(to: parts[last].id, offset: endOffset - placement.tops[last], animated: animated, isToEnd: true)
    }

    func scroll(to rowID: String, offset: CGFloat = 0, animated: Bool, now: Double = CACurrentMediaTime(), isToEnd: Bool = false) {
        guard isPlaced, let (id, offset) = find(rowID, offset: offset), let row = index[id] else {
            wanted = (rowID, offset, animated)
            // The last time may have failed.
            askedAbove = nil
            return askForEarlierRows()
        }
        wanted = nil
        touchedID = nil
        isFollowing = false
        let away = surface.viewport.minY - goal(row, offset)
        let distance = animated && !reduceMotion ? min(max(away, -motion.longJump), motion.longJump) : 0
        glide = distance != 0 ? .init(target: id, offset: offset, distance: distance, start: now, isToEnd: isToEnd) : nil
        settle(keeping: .init(id: id, top: glide == nil ? -offset : placement.tops[row] - goal(row, offset) - distance))
        if glide == nil { surface.stopGliding(); arrive(isToEnd: isToEnd) } else { surface.startGliding() }
    }

    /// Where the top edge ends up. The ends of the page can keep the row from getting there.
    private func goal(_ row: Int, _ offset: CGFloat) -> CGFloat { min(max(0, placement.tops[row] + offset), endOffset) }

    func scrollToStart() {
        readerTouched()
        if let first = parts.first { scroll(to: first.id, animated: true) }
    }

    func voiceOverReached(_ id: String) {
        readerTouched()
        scroll(to: id, animated: false)
    }

    func glide(now: Double) {
        guard let glide else { return surface.stopGliding() }
        let progress = min(1, max(0, (now - glide.start) / motion.duration))
        let left = glide.distance * pow(1 - progress, 3)
        if progress < 1, let row = index[glide.target] {
            settle(keeping: .init(id: glide.target, top: placement.tops[row] - goal(row, glide.offset) - left))
        } else {
            settle(keeping: .init(id: glide.target, top: -glide.offset))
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
        guard let held = anchor(evenWhenFollowing: true), var part = index[held.id] else { return nil }
        // The line below a request can be gone later.
        if parts[part].place.requestEnd != nil { part += part + 1 < parts.count ? 1 : -1 }
        guard parts.indices.contains(part), let row = index[parts[part].place.rowID] else { return nil }
        return (parts[row].id, surface.viewport.minY - placement.tops[row])
    }

    private func anchor(evenWhenFollowing: Bool = false, among remaining: Set<String>? = nil) -> Anchor? {
        guard isPlaced else { return nil }
        if let glide, let row = index[glide.target] { return .init(id: glide.target, top: placement.tops[row] - surface.viewport.minY) }
        guard evenWhenFollowing || !isFollowing else { return nil }
        let top = surface.viewport.minY
        let visible = placement.rows(from: top, to: surface.viewport.maxY).filter { measured.contains(parts[$0].id) && remaining?.contains(parts[$0].id) != false }
        // A row cut by the top edge can wrap anew above it. The first one whose top shows cannot move unseen.
        guard let row = visible.first(where: { placement.tops[$0] >= top && placement.tops[$0] < top + surface.viewport.height / 2 }) ?? visible.first
        else { return nil }
        return .init(id: parts[row].id, top: placement.tops[row] - top)
    }

    private func anchor(on rowID: String) -> Anchor? {
        distanceFromTop(of: rowID).map { .init(id: rowID, top: $0) }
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
        noteReadBack()
        if wanted == nil, glide == nil { rowsShown() }
        askForEarlierRows()
    }

    private func noteReadBack() {
        if isFollowing { insetAtEnd = bottomInset }
        let distance = isFollowing ? 0 : max(0, placement.height + insetAtEnd - surface.viewport.maxY)
        if let readBack, readBack.distance != distance { readBack.distance = distance }
    }

    private func askForEarlierRows() {
        guard !parts.isEmpty else { return }
        let isMissingRow = wanted.map { find($0.rowID, offset: 0) == nil } ?? false
        guard surface.viewport.minY < surface.viewport.height || isMissingRow else { return askedAbove = nil }
        guard let loadEarlier else {
            if isMissingRow { wanted = nil; jumpStopped() }
            return
        }
        guard let first = parts.first?.id, first != askedAbove else { return }
        askedAbove = first
        loadEarlier()
    }

    /// A jump to a row that did not come has ended. Another one may ask again.
    func earlierRowsFailed() {
        guard let place = wanted, find(place.rowID, offset: 0) == nil else { return }
        wanted = nil
        askedAbove = nil
        jumpStopped()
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
        isPlaced && !isCovered
            && placement.rows(from: surface.viewport.minY, to: surface.viewport.maxY - bottomInset).contains { parts[$0].place.rowID == rowID }
    }
    /// The rows whose end the reader can see.
    var seenRowIDs: [String] {
        guard isPlaced, !isCovered else { return [] }
        let end = surface.viewport.maxY - bottomInset
        return placement.rows(from: surface.viewport.minY, to: end).filter { parts[$0].place.isLast && placement.frame(of: $0, width: size.width).maxY <= end + 1 }
            .map { parts[$0].place.rowID }
    }
    func distanceFromTop(of rowID: String) -> CGFloat? { isPlaced ? index[rowID].map { placement.tops[$0] - surface.viewport.minY } : nil }
    private var isCovered: Bool { surface.viewport.height <= bottomInset }

    var shownIDs: [String] { shown.keys.sorted { index[$0]! < index[$1]! } }
    var keptCells: Int { shown.count + spare.count }
    func shownView(at row: Int) -> PlatformListView? { shown[parts[row].id]?.cell.view }
    func frame(at row: Int) -> CGRect { isPlaced ? placement.frame(of: row, width: size.width) : .zero }
    func row(of view: PlatformListView) -> Int? { shown.first { $0.value.cell.view === view }.flatMap { index[$0.key] } }
    func cellFrame(_ id: String) -> CGRect? { shown[id]?.cell.view.frame }
    var cellBottomOfLastRow: CGFloat { placement.height }
    func topOfRow(_ id: String) -> CGFloat? { index[id].map { placement.tops[$0] } }

    func spokenText(at row: Int) -> String { spokenText(parts[row]) }
}

private extension ConversationRow {
    func shows(_ recordID: String) -> Bool {
        if case .steps(let group) = content { return group.steps.contains { $0.id == recordID } || group.notes.contains { $0.id == recordID } }
        return id == recordID
    }
}
