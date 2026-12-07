import Foundation

/// The text and faintness of each cell in a screen dump from
/// `zmx history --vt --screen`. It interprets only what such a dump
/// contains: printable text, SGR faint, cursor moves, and line feeds.
/// Every other sequence is skipped.
struct TerminalScreenRows {
    struct Cell: Equatable {
        var char: Character
        var faint: Bool
    }

    private(set) var rows: [[Cell]] = []

    init(vt: String) {
        var row = 0, col = 0, faint = false
        var scalars = Array(vt.unicodeScalars)[...]

        func put(_ char: Character) {
            while rows.count <= row { rows.append([]) }
            while rows[row].count < col { rows[row].append(Cell(char: " ", faint: false)) }
            let cell = Cell(char: char, faint: faint)
            if col < rows[row].count { rows[row][col] = cell } else { rows[row].append(cell) }
            col += 1
        }

        while let scalar = scalars.popFirst() {
            switch scalar {
            case "\u{1B}":
                guard let next = scalars.popFirst() else { break }
                switch next {
                case "[":
                    var parameters = ""
                    var final: Unicode.Scalar?
                    while let s = scalars.popFirst() {
                        if (0x40...0x7E).contains(s.value) { final = s; break }
                        parameters.unicodeScalars.append(s)
                    }
                    guard let final else { break }
                    // Private sequences such as `ESC [ > 4 ; 2 m` change no cells.
                    if let first = parameters.unicodeScalars.first, "<=>?".unicodeScalars.contains(first) { break }
                    let numbers = parameters.split(separator: ";", omittingEmptySubsequences: false).map { Int($0) }
                    let n = max(numbers.first.flatMap { $0 } ?? 1, 1)
                    switch final {
                    case "m": faint = Self.faint(after: numbers, current: faint)
                    case "C": col += n
                    case "D": col = max(col - n, 0)
                    case "A": row = max(row - n, 0)
                    case "B": row += n
                    case "G": col = n - 1
                    case "H", "f":
                        row = max((numbers.first.flatMap { $0 } ?? 1) - 1, 0)
                        col = max((numbers.count > 1 ? numbers[1] ?? 1 : 1) - 1, 0)
                    case "K":
                        if row < rows.count, col < rows[row].count, (numbers.first.flatMap { $0 } ?? 0) == 0 {
                            rows[row].removeSubrange(col...)
                        }
                    default: break
                    }
                case "]":
                    // OSC, ended by BEL or ESC \.
                    while let s = scalars.popFirst() {
                        if s == "\u{07}" { break }
                        if s == "\u{1B}" { _ = scalars.popFirst(); break }
                    }
                case "(", ")", "*", "+":
                    _ = scalars.popFirst()
                default:
                    break
                }
            case "\n":
                row += 1
                col = 0
            case "\r":
                col = 0
            case "\t":
                col = (col / 8 + 1) * 8
            default:
                if scalar.value >= 0x20, scalar.value != 0x7F { put(Character(scalar)) }
            }
        }
    }

    /// Row `index` as text, without trailing blanks.
    func text(_ index: Int) -> String {
        guard index < rows.count else { return "" }
        var text = String(rows[index].map(\.char))
        while text.last == " " { text.removeLast() }
        return text
    }

    /// SGR parameters, skipping the color arguments of 38, 48, and 58.
    private static func faint(after numbers: [Int?], current: Bool) -> Bool {
        var faint = current
        var index = 0
        while index < numbers.count {
            let value = numbers[index] ?? 0
            switch value {
            case 0: faint = false
            case 2: faint = true
            case 22: faint = false
            case 38, 48, 58:
                let mode = index + 1 < numbers.count ? numbers[index + 1] : nil
                index += mode == 5 ? 2 : mode == 2 ? 4 : 0
            default: break
            }
            index += 1
        }
        return faint
    }
}
