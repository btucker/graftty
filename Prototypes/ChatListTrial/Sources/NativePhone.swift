#if os(iOS)
import SwiftUI

@MainActor final class NativeList: NSObject, TrialList, UICollectionViewDataSource, UICollectionViewDelegate {
    private final class Layout: UICollectionViewLayout {
        final class Context: UICollectionViewLayoutInvalidationContext {}
        unowned var owner: NativeList!
        private var tops: [CGFloat] = [0]
        override class var invalidationContextClass: AnyClass { Context.self }

        override func prepare() {
            guard tops.count != owner.rows.count + 1 || owner.heightsChanged else { return }
            owner.heightsChanged = false
            tops = [0]
            tops.reserveCapacity(owner.rows.count + 1)
            for row in owner.rows { tops.append(tops.last! + owner.metrics.height(row)) }
        }
        func top(_ item: Int) -> CGFloat { tops[min(item, tops.count - 1)] }
        func item(at y: CGFloat) -> Int {
            var low = 0, high = max(0, tops.count - 2)
            while low < high { let mid = (low + high + 1) / 2; if tops[mid] <= y { low = mid } else { high = mid - 1 } }
            return low
        }
        override var collectionViewContentSize: CGSize { CGSize(width: owner.metrics.width, height: tops.last!) }
        override func layoutAttributesForItem(at path: IndexPath) -> UICollectionViewLayoutAttributes? {
            guard path.item + 1 < tops.count else { return nil }
            let attributes = UICollectionViewLayoutAttributes(forCellWith: path)
            attributes.frame = CGRect(x: 0, y: tops[path.item], width: owner.metrics.width, height: tops[path.item + 1] - tops[path.item])
            return attributes
        }
        override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
            guard tops.count > 1 else { return [] }
            return (item(at: rect.minY) ... item(at: rect.maxY)).compactMap { layoutAttributesForItem(at: [0, $0]) }
        }
        override func shouldInvalidateLayout(forPreferredLayoutAttributes preferred: UICollectionViewLayoutAttributes, withOriginalAttributes original: UICollectionViewLayoutAttributes) -> Bool {
            let row = owner.rows[original.indexPath.item]
            if owner.metrics.measured(row) == nil { owner.metrics.record(original.size.height, for: row) }
            return abs(preferred.size.height - original.size.height) > 0.5
        }
        override func invalidationContext(forPreferredLayoutAttributes preferred: UICollectionViewLayoutAttributes, withOriginalAttributes original: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutInvalidationContext {
            let context = super.invalidationContext(forPreferredLayoutAttributes: preferred, withOriginalAttributes: original)
            let delta = preferred.size.height - original.size.height
            owner.metrics.record(preferred.size.height, for: owner.rows[original.indexPath.item])
            owner.heightsChanged = true
            context.contentSizeAdjustment = CGSize(width: 0, height: delta)
            if owner.following || original.frame.minY < owner.collection.contentOffset.y { context.contentOffsetAdjustment = CGPoint(x: 0, y: delta) }
            return context
        }
    }

    private let layout = Layout()
    fileprivate lazy var collection = UICollectionView(frame: .zero, collectionViewLayout: layout)
    fileprivate var rows: [TrialRow] = []
    fileprivate var metrics = RowMetrics()
    fileprivate var heightsChanged = true
    private lazy var registration = UICollectionView.CellRegistration<UICollectionViewCell, TrialRow> { cell, _, row in
        cell.contentConfiguration = UIHostingConfiguration { TrialRowView(row: row).equatable().id(row.id) }.margins(.all, 0)
    }
    var following = true
    var view: PlatformView { collection }
    var scrollView: PlatformScrollView? { collection }

    override init() {
        super.init()
        layout.owner = self
        _ = registration
        collection.dataSource = self
        collection.delegate = self
        collection.contentInsetAdjustmentBehavior = .never
        collection.backgroundColor = .clear
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { rows.count }
    func collectionView(_ collectionView: UICollectionView, cellForItemAt path: IndexPath) -> UICollectionViewCell {
        collectionView.dequeueConfiguredReusableCell(using: registration, for: path, item: rows[path.item])
    }

    func show(_ new: [TrialRow]) {
        let anchor = following ? nil : readingLine()
        let old = rows
        metrics.width = collection.bounds.width
        let sameShape = new.count == old.count && zip(old, new).allSatisfy { $0.id == $1.id }
        UIView.performWithoutAnimation {
            if old.isEmpty {
                rows = new
                heightsChanged = true
                collection.reloadData()
            } else if sameShape {
                let changed = new.indices.filter { new[$0].version != old[$0].version }.map { IndexPath(item: $0, section: 0) }
                rows = new
                collection.reconfigureItems(at: changed)
            } else {
                let change = new.map(\.id).difference(from: old.map(\.id))
                collection.performBatchUpdates {
                    rows = new
                    heightsChanged = true
                    collection.deleteItems(at: change.removals.map { if case .remove(let offset, _, _) = $0 { [0, offset] } else { [0, 0] } })
                    collection.insertItems(at: change.insertions.map { if case .insert(let offset, _, _) = $0 { [0, offset] } else { [0, 0] } })
                }
            }
            settle(anchor)
        }
    }

    func jump(to id: String) {
        following = false
        UIView.performWithoutAnimation { settle((id, 0)) }
    }

    private func readingLine() -> (id: String, offset: CGFloat)? {
        guard !rows.isEmpty else { return nil }
        let y = collection.contentOffset.y
        let item = layout.item(at: y)
        return (rows[item].id, y - layout.top(item))
    }

    private func settle(_ anchor: (id: String, offset: CGFloat)?) {
        let item = anchor.flatMap { anchor in rows.firstIndex { $0.id == anchor.id } }
        for _ in 0 ..< 6 {
            collection.layoutIfNeeded()
            let limit = max(0, layout.collectionViewContentSize.height - collection.bounds.height)
            let y: CGFloat
            if let item, let anchor { y = min(max(0, layout.top(item) + anchor.offset), limit) }
            else if following { y = limit } else { return }
            if abs(collection.contentOffset.y - y) < 0.5 { return }
            collection.contentOffset.y = y
        }
    }
}
#endif
