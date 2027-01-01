import SwiftUI

#if os(macOS)
typealias PlatformScrollView = NSScrollView
#else
typealias PlatformScrollView = UIScrollView
#endif

/// What the harness drives. Both candidates do everything else themselves.
@MainActor protocol TrialList: AnyObject {
    var view: PlatformView { get }
    var scrollView: PlatformScrollView? { get }
    var following: Bool { get set }
    func show(_ rows: [TrialRow])
    func jump(to id: String)
}

struct RowMetrics {
    private var heights: [String: (version: Int, height: CGFloat)] = [:]
    var width: CGFloat = 0 { didSet { if width != oldValue { heights = [:] } } }

    func measured(_ row: TrialRow) -> CGFloat? {
        guard let known = heights[row.id], known.version == row.version else { return nil }
        return known.height
    }

    func height(_ row: TrialRow) -> CGFloat { heights[row.id]?.height ?? estimate(row) }
    mutating func record(_ height: CGFloat, for row: TrialRow) { heights[row.id] = (row.version, height) }

    private func estimate(_ row: TrialRow) -> CGFloat {
        let perLine = max(20, min(width, 760) / 7.2)
        func lines(_ text: String) -> CGFloat { (CGFloat(text.utf8.count) / perLine).rounded(.up) * 17 }
        switch row.kind {
        case .bubble(let text): return lines(text) + 38
        case .steps(let commands, let open): return 35 + (open ? CGFloat(commands.count) * 22 : 0)
        case .image: return 198
        case .results: return 50
        case .answer(let blocks):
            return 8 + blocks.reduce(0) { sum, block in
                switch block {
                case .paragraph(let text): sum + lines(text) + 10
                case .code(let text): sum + CGFloat(text.split(separator: "\n").count) * 16 + 30
                case .table(let cells, _): sum + CGFloat(cells.count) * 39
                }
            }
        }
    }
}
