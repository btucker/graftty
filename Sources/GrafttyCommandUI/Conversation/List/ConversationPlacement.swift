import CoreGraphics

/// Where rows of known or expected heights sit in one column.
struct ConversationPlacement {
    private(set) var tops: [CGFloat] = [0]

    var count: Int { tops.count - 1 }
    var height: CGFloat { tops[count] }

    mutating func place(_ heights: some Sequence<CGFloat>) {
        tops.removeAll(keepingCapacity: true)
        tops.append(0)
        var top: CGFloat = 0
        for height in heights {
            top += height
            tops.append(top)
        }
    }

    func index(at y: CGFloat) -> Int {
        var low = 0, high = max(0, count - 1)
        while low < high {
            let middle = (low + high + 1) / 2
            if tops[middle] <= y { low = middle } else { high = middle - 1 }
        }
        return low
    }

    func rows(from top: CGFloat, to bottom: CGFloat) -> Range<Int> {
        count == 0 ? 0 ..< 0 : index(at: top) ..< index(at: bottom) + 1
    }

    func frame(of index: Int, width: CGFloat) -> CGRect {
        CGRect(x: 0, y: tops[index], width: width, height: tops[index + 1] - tops[index])
    }
}
