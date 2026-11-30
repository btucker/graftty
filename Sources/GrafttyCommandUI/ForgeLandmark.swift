import Foundation
import GrafttyProtocol

/// Where a pull request landmark sits among an agent's messages, and how it reads.
public enum ConversationMapLayout {
    /// Where a landmark sits among an agent's timed messages: between the ones before and
    /// after it in proportion to the time elapsed, or nil when it precedes them all.
    public static func forgeRow(for event: ForgeEvent, marks: [(row: Int, timestamp: Double)]) -> Int? {
        let ordered = marks.sorted { $0.timestamp < $1.timestamp }
        guard let before = ordered.last(where: { $0.timestamp <= event.timestamp }) else { return nil }
        guard let after = ordered.first(where: { $0.timestamp > event.timestamp }), after.timestamp > before.timestamp else { return before.row }
        let fraction = (event.timestamp - before.timestamp) / (after.timestamp - before.timestamp)
        return before.row + Int((Double(after.row - before.row) * fraction).rounded())
    }

    static func forgeHeading(_ event: ForgeEvent) -> String {
        let action: String
        switch event.kind {
        case .opened: action = "Opened"
        case .pushed: action = "Pushed"
        case .merged: action = "Merged"
        case .closed: action = "Closed"
        }
        let checks: String? = switch event.checks {
        case "success": "checks passed"
        case "failure": "checks failed"
        case "pending": "checks running"
        default: nil
        }
        return ([action + (event.shortCommit.map { " \($0)" } ?? ""), "#\(event.number)", checks].compactMap { $0 }).joined(separator: " · ")
    }
}

/// Where a jump into a terminal goes. Rows change when staging resizes a terminal, so a
/// jump finds a message again and counts rows from it.
public struct ScrollbackAnchor: Equatable, Sendable {
    public let eventID: String
    public let offset: Int
    public init(eventID: String, offset: Int) { self.eventID = eventID; self.offset = offset }
}
