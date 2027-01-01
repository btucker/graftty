import Foundation

enum TrialBlock: Equatable {
    case paragraph(String)
    case code(String)
    case table([[String]], hasHeader: Bool)
}

struct TrialRow: Identifiable {
    enum Kind {
        case bubble(String)
        case steps([String], open: Bool)
        case answer([TrialBlock])
        case image(Int)
        case results
    }

    let id: String
    var version = 0
    var kind: Kind
}

/// Made-up data at the sizes in the design's "It must stay smooth with" table.
struct TrialData {
    let split: Bool
    private(set) var rows: [TrialRow] = []
    private let words = "the build finished and every check passed after we moved the parser into its own file so the next step is to measure how long it takes when many rows arrive at once".split(separator: " ").map(String.init)

    static let requests = 300
    static let images = 400
    static let steps = 7_000

    init(split: Bool) {
        self.split = split
        var image = 0
        for request in 0 ..< Self.requests {
            rows.append(.init(id: "r\(request)-you", kind: .bubble(text(40 + (request * 37) % 300, seed: request))))
            rows.append(.init(id: "r\(request)-steps", kind: .steps(commands(Self.steps / Self.requests, request), open: false)))
            for _ in 0 ..< (request % 3 == 0 ? 2 : 1) where image < Self.images {
                rows.append(.init(id: "image\(image)", kind: .image(image)))
                image += 1
            }
            if request == Self.requests - 6 {
                rows += answer(id: "r\(request)-answer", blocks: heavyBlocks())
            } else {
                rows += answer(id: "r\(request)-answer", blocks: ordinaryBlocks(request))
            }
            rows.append(.init(id: "r\(request)-results", kind: .results))
        }
        rows += answer(id: "tail", blocks: [.paragraph("Starting.")])
    }

    static let longStepsID = "r\(requests - 3)-steps"

    func answer(id: String, blocks: [TrialBlock]) -> [TrialRow] {
        guard split else { return [.init(id: id, kind: .answer(blocks))] }
        var items: [TrialRow] = []
        for (index, block) in blocks.enumerated() {
            if case .table(let cells, _) = block {
                for start in stride(from: 0, to: cells.count, by: 10) {
                    let part = Array(cells[start ..< min(start + 10, cells.count)])
                    items.append(.init(id: "\(id)#\(index).\(start)", kind: .answer([.table(part, hasHeader: start == 0)])))
                }
            } else {
                items.append(.init(id: index == 0 ? id : "\(id)#\(index)", kind: .answer([block])))
            }
        }
        return items
    }

    func longSteps(open: Bool) -> [TrialRow] {
        let all = commands(2_000, 9)
        guard open, split else { return [.init(id: Self.longStepsID, version: 1, kind: .steps(all, open: open))] }
        return [.init(id: Self.longStepsID, version: 1, kind: .steps(all, open: false))]
            + stride(from: 0, to: all.count, by: 20).map { start in
                .init(id: "\(Self.longStepsID)#\(start)", kind: .steps(Array(all[start ..< start + 20]), open: true))
            }
    }

    func earlier(_ count: Int) -> [TrialRow] {
        (0 ..< count).map { .init(id: "earlier\($0)", kind: .answer([.paragraph(text(300, seed: $0))])) }
    }

    func text(_ length: Int, seed: Int) -> String {
        var out = ""
        var index = seed
        while out.count < length {
            out += words[(index * 7 + seed) % words.count] + " "
            index += 1
        }
        return out
    }

    func paragraphs(characters: Int) -> [TrialBlock] {
        (0 ..< characters / 400).map { .paragraph(text(400, seed: $0)) }
    }

    private func commands(_ count: Int, _ seed: Int) -> [String] {
        (0 ..< count).map { "swift test --filter Suite\(seed)_\($0) | tail -\($0 % 50)" }
    }

    private func heavyBlocks() -> [TrialBlock] {
        let table = (0 ..< 100).map { row in (0 ..< 8).map { text(8 + (row + $0) % 20, seed: row * 8 + $0) } }
        return paragraphs(characters: 20_000) + [.table(table, hasHeader: true)]
    }

    private func ordinaryBlocks(_ request: Int) -> [TrialBlock] {
        var blocks: [TrialBlock] = (0 ... request % 4).map { .paragraph(text(120 + ($0 * 90 + request * 31) % 500, seed: request + $0)) }
        if request % 5 == 0 { blocks.append(.code((0 ..< 12).map { "let value\($0) = measure(row: \($0), width: 720)" }.joined(separator: "\n"))) }
        if request % 11 == 0 { blocks.append(.table((0 ..< 6).map { row in (0 ..< 3).map { text(14, seed: row + $0) } }, hasHeader: true)) }
        return blocks
    }
}
