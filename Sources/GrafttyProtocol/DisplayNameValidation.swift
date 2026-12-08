import Foundation

public enum DisplayNameValidationError: LocalizedError, Equatable {
    case empty
    case invalidCharacters

    public var errorDescription: String? {
        switch self {
        case .empty: "Enter a name."
        case .invalidCharacters: "Enter a name on one line without control characters."
        }
    }

    public static func normalized(_ input: String) throws -> String {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw Self.empty }
        guard !name.unicodeScalars.contains(where: {
            $0.properties.generalCategory == .control || CharacterSet.newlines.contains($0)
        }) else {
            throw Self.invalidCharacters
        }
        return name
    }
}
