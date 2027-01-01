#if os(macOS)
import SwiftUI

@MainActor final class NativeList: NSObject, TrialList, NSTableViewDataSource, NSTableViewDelegate {
    private final class Cell: NSTableCellView {
        private let controller = NSHostingController(rootView: AnyView(EmptyView()))
        override init(frame: NSRect) {
            super.init(frame: frame)
            controller.sizingOptions = []
            controller.view.autoresizingMask = [.width, .height]
            addSubview(controller.view)
        }
        func show(_ row: TrialRow) { controller.rootView = AnyView(TrialRowView(row: row).equatable().id(row.id)) }
        func height(width: CGFloat) -> CGFloat { controller.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height.rounded(.up) }
        required init?(coder: NSCoder) { nil }
    }

    private let table = NSTableView()
    private let scroll = NSScrollView()
    /// Cells laid out to learn a height, waiting for the table to ask for them.
    private var prepared: [String: Cell] = [:]
    private var rows: [TrialRow] = []
    private var index: [String: Int] = [:]
    private var metrics = RowMetrics()
    private var isSettling = false
    var following = true
    var view: PlatformView { scroll }
    var scrollView: PlatformScrollView? { scroll }

    override init() {
        super.init()
        table.addTableColumn(NSTableColumn(identifier: .init("row")))
        table.headerView = nil
        table.style = .plain
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none
        table.backgroundColor = .clear
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(moved), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { max(1, metrics.height(rows[row])) }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        prepared.removeValue(forKey: rows[row].id) ?? cell(showing: rows[row])
    }

    private func cell(showing row: TrialRow) -> Cell {
        let id = NSUserInterfaceItemIdentifier("cell")
        let cell = table.makeView(withIdentifier: id, owner: nil) as? Cell ?? { let cell = Cell(); cell.identifier = id; return cell }()
        cell.show(row)
        return cell
    }

    func show(_ new: [TrialRow]) {
        let anchor = following ? nil : readingLine()
        let old = rows
        rows = new
        metrics.width = scroll.contentSize.width
        let sameShape = new.count == old.count && zip(old, new).allSatisfy { $0.id == $1.id }
        if sameShape {
            let changed = new.indices.filter { new[$0].version != old[$0].version }
            remeasure(changed.filter { table.view(atColumn: 0, row: $0, makeIfNecessary: false) != nil })
        } else {
            index = Dictionary(uniqueKeysWithValues: new.enumerated().map { ($1.id, $0) })
            let change = new.map(\.id).difference(from: old.map(\.id))
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                if old.isEmpty { table.reloadData() } else {
                    table.beginUpdates()
                    for case .remove(let offset, _, _) in change.removals.reversed() { table.removeRows(at: [offset]) }
                    for case .insert(let offset, _, _) in change.insertions { table.insertRows(at: [offset]) }
                    table.endUpdates()
                }
            }
        }
        settle(anchor: anchor)
    }

    func jump(to id: String) {
        following = false
        settle(anchor: (id, 0))
    }

    @objc private func moved() {
        guard !isSettling, !rows.isEmpty else { return }
        settle(anchor: following ? nil : readingLine())
    }

    private func readingLine() -> (id: String, offset: CGFloat)? {
        let visible = scroll.contentView.bounds
        let range = table.rows(in: visible)
        for row in range.lowerBound ..< range.upperBound where metrics.measured(rows[row]) != nil {
            return (rows[row].id, visible.minY - table.rect(ofRow: row).minY)
        }
        return nil
    }

    private func settle(anchor: (id: String, offset: CGFloat)?) {
        isSettling = true
        defer { isSettling = false }
        for _ in 0 ..< 6 {
            place(anchor)
            let near = table.rows(in: scroll.contentView.bounds.insetBy(dx: 0, dy: -300))
            let unknown = (near.lowerBound ..< near.upperBound).filter { metrics.measured(rows[$0]) == nil }
            if unknown.isEmpty { prepared = [:]; return }
            remeasure(unknown)
        }
        place(anchor)
    }

    private func place(_ anchor: (id: String, offset: CGFloat)?) {
        let y: CGFloat
        if let anchor, let row = index[anchor.id] { y = table.rect(ofRow: row).minY + anchor.offset }
        else if following { y = table.bounds.height - scroll.contentSize.height }
        else { return }
        let clip = scroll.contentView
        let target = NSPoint(x: 0, y: min(max(0, y), max(0, table.bounds.height - scroll.contentSize.height)))
        if abs(clip.bounds.minY - target.y) > 0.01 {
            clip.scroll(to: target)
            scroll.reflectScrolledClipView(clip)
        }
    }

    private func remeasure(_ changed: [Int]) {
        for row in changed {
            let cell: Cell
            if let shown = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? Cell {
                cell = shown
                cell.show(rows[row])
            } else {
                cell = self.cell(showing: rows[row])
                prepared[rows[row].id] = cell
            }
            metrics.record(cell.height(width: metrics.width), for: rows[row])
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            table.noteHeightOfRows(withIndexesChanged: IndexSet(changed))
        }
    }
}
#endif
