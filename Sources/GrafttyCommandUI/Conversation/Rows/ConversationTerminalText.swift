import Foundation

/// What a terminal would show after printing some output.
enum ConversationTerminalText {
    enum Ink: Equatable { case palette(Int), rgb(UInt8, UInt8, UInt8) }

    struct Style: Equatable {
        var color: Ink?
        var isBold = false
        var isDim = false
    }

    struct Run: Equatable {
        var text: String
        var style = Style()
    }

    struct Line: Equatable {
        var runs: [Run] = []
        var text: String { runs.map(\.text).joined() }
    }

    static func lines(_ output: String) -> [Line] {
        guard output.utf8.contains(where: { $0 < 0x20 && $0 != 0x0A && $0 != 0x09 }) else {
            var lines = output.split(separator: "\n", omittingEmptySubsequences: false).map { Line(runs: $0.isEmpty ? [] : [.init(text: String($0))]) }
            if lines.last?.runs.isEmpty == true { lines.removeLast() }
            return lines
        }
        var screen = Screen()
        screen.print(output)
        return screen.lines
    }

    private struct Cell { var scalar: Unicode.Scalar; var style: Int }

    private struct Screen {
        /// Nobody's output is this wide on purpose.
        private static let farthestJump = 500

        private var rows: [[Cell]] = [[]]
        private var row = 0
        private var column = 0
        private var styles = [Style()]
        private var style = 0

        var lines: [Line] {
            var lines = rows.map { row in
                var line = Line(), start = row.startIndex
                while start < row.endIndex {
                    let end = row[start...].firstIndex { $0.style != row[start].style } ?? row.endIndex
                    var text = String.UnicodeScalarView()
                    text.append(contentsOf: row[start ..< end].lazy.map(\.scalar))
                    line.runs.append(.init(text: String(text), style: styles[row[start].style]))
                    start = end
                }
                return line
            }
            if lines.last?.runs.isEmpty == true { lines.removeLast() }
            return lines
        }

        mutating func print(_ output: String) {
            var rest = output.unicodeScalars[...]
            while let scalar = rest.popFirst() {
                switch scalar {
                case "\u{1B}": escape(&rest)
                case "\n":
                    row += 1
                    column = 0
                    if row == rows.count { rows.append([]) }
                case "\r": column = 0
                case "\u{8}": column = max(0, column - 1)
                case "\t": write(scalar)
                case _ where scalar.value < 0x20 || scalar.value == 0x7F: break
                default: write(scalar)
                }
            }
        }

        private mutating func write(_ scalar: Unicode.Scalar) {
            while rows[row].count < column { rows[row].append(.init(scalar: " ", style: 0)) }
            let cell = Cell(scalar: scalar, style: style)
            if column < rows[row].count { rows[row][column] = cell } else { rows[row].append(cell) }
            column += 1
        }

        private mutating func escape(_ rest: inout Substring.UnicodeScalarView) {
            switch rest.popFirst() {
            case "[":
                var parameters = ""
                while let scalar = rest.popFirst() {
                    if (0x40 ... 0x7E).contains(scalar.value) { return control(scalar, parameters) }
                    parameters.unicodeScalars.append(scalar)
                }
            case "]", "P", "_", "^":
                while let scalar = rest.popFirst() {
                    if scalar == "\u{7}" { return }
                    if scalar == "\u{1B}" { _ = rest.popFirst(); return }
                }
            case "(", ")", "#": _ = rest.popFirst()
            default: break
            }
        }

        private mutating func control(_ command: Unicode.Scalar, _ parameters: String) {
            let numbers = parameters.split(whereSeparator: { $0 == ";" || $0 == ":" }).map { Int($0) ?? 0 }
            let first = numbers.first ?? 0, distance = min(max(1, first), Self.farthestJump)
            switch command {
            case "m": color(numbers.isEmpty ? [0] : numbers)
            case "A": row = max(0, row - distance)
            case "B": row = min(rows.count - 1, row + distance)
            case "C": column += distance
            case "D": column = max(0, column - distance)
            case "G": column = distance - 1
            case "H", "f": (row, column) = (0, 0)
            case "K":
                let end = min(column, rows[row].count)
                switch first {
                case 0: rows[row].removeSubrange(end...)
                case 2: rows[row] = []
                default: for index in 0 ..< end { rows[row][index] = .init(scalar: " ", style: 0) }
                }
            case "J":
                if first == 0 {
                    rows[row].removeSubrange(min(column, rows[row].count)...)
                    rows.removeSubrange((row + 1)...)
                } else {
                    rows = [[]]
                    (row, column) = (0, 0)
                }
            default: break
            }
        }

        private mutating func color(_ numbers: [Int]) {
            var new = styles[style], index = 0
            while index < numbers.count {
                let number = numbers[index]
                switch number {
                case 0: new = Style()
                case 1: new.isBold = true
                case 2: new.isDim = true
                case 22: (new.isBold, new.isDim) = (false, false)
                case 30 ... 37: new.color = .palette(number - 30)
                case 90 ... 97: new.color = .palette(number - 90 + 8)
                case 39: new.color = nil
                case 38, 48:
                    let rest = numbers[(index + 1)...]
                    let ink = Self.longColor(rest)
                    if number == 38, let ink { new.color = ink }
                    index += rest.first == 5 ? 2 : rest.first == 2 ? 4 : 0
                default: break
                }
                index += 1
            }
            guard new != styles[style] else { return }
            if let known = styles.firstIndex(of: new) { style = known } else {
                styles.append(new)
                style = styles.count - 1
            }
        }

        private static func longColor(_ numbers: ArraySlice<Int>) -> Ink? {
            let numbers = Array(numbers)
            if numbers.count >= 4, numbers[0] == 2 {
                let parts = numbers[1 ... 3].map { UInt8(min(max(0, $0), 255)) }
                return .rgb(parts[0], parts[1], parts[2])
            }
            guard numbers.count >= 2, numbers[0] == 5 else { return nil }
            switch numbers[1] {
            case 0 ..< 16: return .palette(numbers[1])
            case 16 ..< 232:
                let value = numbers[1] - 16
                let levels = [value / 36, (value / 6) % 6, value % 6]
                let parts = levels.map { level -> UInt8 in
                    level == 0 ? 0 : UInt8(55 + level * 40)
                }
                return .rgb(parts[0], parts[1], parts[2])
            case 232 ..< 256:
                let gray = UInt8(8 + (numbers[1] - 232) * 10)
                return .rgb(gray, gray, gray)
            default: return nil
            }
        }
    }
}
