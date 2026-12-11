import Foundation

struct ChatDiffLine: Identifiable {
    let id: Int
    let number: Int?
    let text: String

    static func lines(_ diff: String) -> [Self] {
        var old: Int?
        var new: Int?
        return diff.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map { index, raw in
            var number: Int?
            if raw.hasPrefix("@@ ") {
                let columns = raw.split(separator: " ")
                if columns.count >= 3 {
                    old = columns[1].dropFirst().split(separator: ",").first.flatMap { Int($0) }
                    new = columns[2].dropFirst().split(separator: ",").first.flatMap { Int($0) }
                }
            } else {
                switch raw.first {
                case "-": number = old; old = old.map { $0 + 1 }
                case "+": number = new; new = new.map { $0 + 1 }
                case " ": number = new; new = new.map { $0 + 1 }; old = old.map { $0 + 1 }
                default: break
                }
            }
            return Self(id: index, number: number, text: String(raw))
        }
    }
}
