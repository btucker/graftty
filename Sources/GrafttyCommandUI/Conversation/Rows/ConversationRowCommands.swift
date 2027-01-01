import GrafttyProtocol
import SwiftUI

/// Sends one command at a time for a row, and keeps why the last one was refused.
@MainActor @Observable final class ConversationRowCommands {
    private(set) var refusal: String?
    @ObservationIgnored private var isWaiting = false

    func perform(_ command: ConversationCommand, in model: ConversationModel, then: @escaping @MainActor () -> Void = {}) {
        guard !isWaiting else { return }
        isWaiting = true
        Task {
            let outcome = await model.perform(command)
            isWaiting = false
            refusal = nil
            switch outcome {
            case .accepted: then()
            case .refused(let reason): refusal = reason
            case .uncertain, .alreadyAnswered, .unknown: refusal = "It’s not known whether that worked."
            }
        }
    }

    func forget() { refusal = nil }
}
