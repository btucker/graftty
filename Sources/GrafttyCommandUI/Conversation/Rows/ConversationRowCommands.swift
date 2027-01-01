import GrafttyProtocol
import SwiftUI

/// Sends one command at a time for each entry of a row, and keeps why the last one was refused.
@MainActor @Observable final class ConversationRowCommands {
    private(set) var refusal: String?
    @ObservationIgnored private var waitingIDs: Set<String> = []

    func perform(_ command: ConversationCommand, for id: String, in model: ConversationModel, then: @escaping @MainActor () -> Void = {}) {
        guard waitingIDs.insert(id).inserted else { return }
        Task {
            let outcome = await model.perform(command)
            waitingIDs.remove(id)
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
