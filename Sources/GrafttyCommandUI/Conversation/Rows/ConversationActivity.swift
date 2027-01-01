import Foundation
import GrafttyProtocol

/// The line that says what the agent does now.
enum ConversationActivity {
    /// A line of its own, for work that neither a step nor arriving text shows.
    static func row(for request: ConversationRequest) -> ConversationRow? {
        guard request.state == .working else { return nil }
        let isShown = request.rows.contains { row in
            switch row.content {
            case .steps(let group): group.isCurrent
            case .message(let record): record.actor != .user && !record.isComplete
            default: false
            }
        }
        return isShown ? nil : .init(id: request.id + "-activity", content: .steps(.init(steps: [], isCurrent: true)))
    }

    static func text(_ group: ConversationStepGroup) -> String {
        for case .step(let step) in group.steps.reversed().lazy.map(\.body) where step.state == .running { return ConversationStepText.name(step) }
        return "Working"
    }

    static func clock(_ elapsed: TimeInterval) -> String {
        let seconds = max(0, Int(elapsed)), tail = String(format: "%02d", seconds % 60)
        guard seconds >= 3_600 else { return "\(seconds / 60):\(tail)" }
        return "\(seconds / 3_600):\(String(format: "%02d", seconds / 60 % 60)):\(tail)"
    }
}

private extension ConversationRecord {
    var isComplete: Bool { if case .message(let message) = body { message.isComplete } else { true } }
}
