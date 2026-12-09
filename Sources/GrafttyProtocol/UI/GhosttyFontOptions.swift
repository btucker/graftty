import Foundation

public struct GhosttyFontOptions: Equatable, Sendable {
    public let size: Double?
    public let families: [String]

    public init(size: Double? = nil, families: [String] = []) {
        self.size = size.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.families = families
    }

    /// Read ordered font families from the portable config. An empty family clears the list.
    public init(parsingConfigText text: String, resolvedSize: Double? = nil) {
        var size: Double?
        var families: [String] = []
        let whitespace = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\u{FEFF}"))
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: whitespace)
            var value = parts[1].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.first == "\"", value.last == "\"" {
                value = String(value.dropFirst().dropLast())
            }
            switch key {
            case "font-size":
                if value.isEmpty { size = nil }
                else if let number = Double(value), number.isFinite, number > 0 { size = number }
            case "font-family":
                if value.isEmpty { families.removeAll() }
                else { families.append(value) }
            default:
                continue
            }
        }
        self.init(size: resolvedSize ?? size, families: families)
    }
}
