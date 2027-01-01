import SwiftUI

/// Places its own rows, because NSTableView averages the heights of rows it has not asked about,
/// and UICollectionView learns a height only once the row is on screen.
@MainActor final class TiledList: NSObject, TrialList {
    private let scroll = TiledScrollView()
    private var rows: [TrialRow] = []
    private var index: [String: Int] = [:]
    private var tops: [CGFloat] = [0]
    private var metrics = RowMetrics()
    private var live: [String: (cell: TiledCell, version: Int)] = [:]
    private var spare: [TiledCell] = []
    private var isSettling = false
    private(set) var corrections = 0
    var following = true
    var view: PlatformView { scroll }
    var scrollView: PlatformScrollView? { scroll }

    override init() {
        super.init()
        scroll.moved = { [unowned self] in moved() }
    }

    func show(_ new: [TrialRow]) {
        let anchor = following ? nil : readingLine()
        rows = new
        index = Dictionary(uniqueKeysWithValues: new.enumerated().map { ($1.id, $0) })
        metrics.width = scroll.viewport.width
        settle(anchor)
    }

    func jump(to id: String) { following = false; settle((id, 0)) }

    private func moved() {
        guard !isSettling, !rows.isEmpty else { return }
        settle(following ? nil : readingLine())
    }

    private func item(at y: CGFloat) -> Int {
        var low = 0, high = max(0, tops.count - 2)
        while low < high { let mid = (low + high + 1) / 2; if tops[mid] <= y { low = mid } else { high = mid - 1 } }
        return low
    }

    private func range(overscan: CGFloat) -> Range<Int> {
        guard !rows.isEmpty else { return 0 ..< 0 }
        let visible = scroll.viewport
        return item(at: visible.minY - overscan) ..< item(at: visible.maxY + overscan) + 1
    }

    private func readingLine() -> (id: String, offset: CGFloat)? {
        guard tops.count == rows.count + 1 else { return nil }
        let y = scroll.viewport.minY
        let known = range(overscan: 0).filter { metrics.measured(rows[$0]) != nil }
        guard let row = known.first(where: { tops[$0] >= y && tops[$0] < y + scroll.viewport.height / 2 }) ?? known.first else { return nil }
        return (rows[row].id, y - tops[row])
    }

    private func settle(_ anchor: (id: String, offset: CGFloat)?) {
        isSettling = true
        defer { isSettling = false }
        for _ in 0 ..< 8 {
            corrections += 1
            tops = [0]
            tops.reserveCapacity(rows.count + 1)
            for row in rows { tops.append(tops.last! + metrics.height(row)) }
            place(anchor)
            let unknown = range(overscan: 300).filter { metrics.measured(rows[$0]) == nil }
            if unknown.isEmpty { break }
            for row in unknown {
                metrics.record(cell(for: rows[row]).height(width: metrics.width), for: rows[row])
            }
        }
        tile()
    }

    private func place(_ anchor: (id: String, offset: CGFloat)?) {
        let height = scroll.viewport.height
        scroll.setContentHeight(max(height, tops.last!), width: metrics.width)
        let y: CGFloat
        if let anchor, let row = index[anchor.id] { y = tops[row] + anchor.offset } else if following { y = tops.last! - height } else { return }
        let target = min(max(0, y), max(0, tops.last! - height))
        if abs(scroll.viewport.minY - target) > 0.01 { scroll.move(to: target) }
    }

    private func cell(for row: TrialRow) -> TiledCell {
        if let shown = live[row.id] {
            if shown.version != row.version { shown.cell.show(row); live[row.id]!.version = row.version }
            return shown.cell
        }
        let cell = spare.popLast() ?? TiledCell()
        cell.show(row)
        live[row.id] = (cell, row.version)
        return cell
    }

    private func tile() {
        let near = range(overscan: 300)
        let wanted = Set(near.map { rows[$0].id })
        for (id, entry) in live where !wanted.contains(id) {
            entry.cell.view.removeFromSuperview()
            live[id] = nil
            if spare.count < 12 { spare.append(entry.cell) }
        }
        for row in near {
            let view = cell(for: rows[row]).view
            let frame = CGRect(x: 0, y: tops[row], width: metrics.width, height: tops[row + 1] - tops[row])
            if view.frame != frame { view.frame = frame }
            if view.superview == nil { scroll.add(view) }
        }
    }
}

#if os(macOS)
private final class TiledScrollView: NSScrollView {
    private final class Document: NSView { override var isFlipped: Bool { true } }
    var moved: () -> Void = {}
    var viewport: CGRect { contentView.bounds }

    override init(frame: NSRect) {
        super.init(frame: frame)
        documentView = Document()
        hasVerticalScroller = true
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(boundsMoved), name: NSView.boundsDidChangeNotification, object: contentView)
    }
    required init?(coder: NSCoder) { nil }
    @objc private func boundsMoved() { moved() }
    func setContentHeight(_ height: CGFloat, width: CGFloat) { documentView!.setFrameSize(CGSize(width: width, height: height)) }
    func move(to y: CGFloat) { contentView.scroll(to: CGPoint(x: 0, y: y)); reflectScrolledClipView(contentView) }
    func add(_ view: NSView) { documentView!.addSubview(view) }
}

@MainActor private final class TiledCell {
    private let controller = NSHostingController(rootView: AnyView(EmptyView()))
    var view: NSView { controller.view }
    init() { controller.sizingOptions = [] }
    func show(_ row: TrialRow) { controller.rootView = AnyView(TrialRowView(row: row).equatable().id(row.id)) }
    func height(width: CGFloat) -> CGFloat { controller.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height.rounded(.up) }
}
#else
private final class TiledScrollView: UIScrollView, UIScrollViewDelegate {
    var moved: () -> Void = {}
    var viewport: CGRect { bounds }

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        contentInsetAdjustmentBehavior = .never
        alwaysBounceVertical = true
    }
    required init?(coder: NSCoder) { nil }
    func scrollViewDidScroll(_ scrollView: UIScrollView) { moved() }
    func setContentHeight(_ height: CGFloat, width: CGFloat) { if contentSize != CGSize(width: width, height: height) { contentSize = CGSize(width: width, height: height) } }
    /// Moving the bounds keeps a flick going. Setting contentOffset would end it.
    func move(to y: CGFloat) { bounds.origin.y = y }
    func add(_ view: UIView) { addSubview(view) }
}

@MainActor private final class TiledCell {
    let view: UIView & UIContentView
    init() { view = Self.hosting(AnyView(EmptyView())).makeContentView() }
    func show(_ row: TrialRow) { view.configuration = Self.hosting(AnyView(TrialRowView(row: row).equatable().id(row.id))) }
    /// A content view accepts only the exact configuration type it was made with.
    private static func hosting(_ content: AnyView) -> some UIContentConfiguration {
        UIHostingConfiguration { content }.margins(.all, 0).minSize(height: 0)
    }
    func height(width: CGFloat) -> CGFloat {
        view.systemLayoutSizeFitting(CGSize(width: width, height: UIView.layoutFittingCompressedSize.height), withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height.rounded(.up)
    }
}
#endif
